import ProsperClipboard
import AppKit
import ProsperDCH
import ProsperEngineKernel
import Combine
import Foundation
import SwiftUI
import ProsperTerminal

// #797 Agent window D1: the sidebar of every dch session and the one conversation
// model behind the detail pane. Fed only by Agent Island's store (its poller is
// the only dch fork); the transcript mapping rides on that same --ls-json read
// (AgentTranscriptMapping, ProsperDCH's since #2726).

/// The sidebar's rows, built from the island store's values. Pure.
enum AgentSidebar {
    enum RowID: Hashable {
        case live(AgentSessionKey)
        /// A History record (its `id`): it can share a key with a live session (#580).
        case history(AgentSessionKey)
        /// #836: a session on another machine, from `dch --ls-json --remote` (Terminal only).
        case remote(host: String, name: String)
    }

    /// #2002 (gap 3): the agent a live row runs, a small symbol on line two that VoiceOver reads by name; nil for a shell.
    enum AgentKind: String {
        case claude = "Claude Code", codex = "Codex"
        var symbol: String { self == .codex ? "chevron.left.forwardslash.chevron.right" : "sparkle" }
        /// dch's `agent` through AgentIsland.runsCodex with no record read (main thread); a row without it (an older
        /// dch) keeps today's rule: Claude by its session id, never Codex.
        static func of(_ s: AgentSession) -> AgentKind? {
            if AgentIsland.runsCodex(s, records: []) { return .codex }
            return s.agent == "claude" || (s.agent == nil && s.claudeSessionID?.isEmpty == false) ? .claude : nil
        }
        /// #3172: a remote row's `agent` word; another word or none: no agent named.
        static func of(word: String?) -> AgentKind? {
            switch word {
            case "claude": .claude
            case "codex": .codex
            default: nil
            }
        }
    }

    /// #836: one `dch --ls-json --remote` row that carries a "host" key: dch writes the plain name and the host apart
    /// (dch.c:16380-16397 at v1.74.0); `stale` is dch's own two-minute cache of a host that missed its probe.
    struct Remote: Equatable, Sendable {
        let host: String
        let name: String
        var alias: String   // #3283: a rename shows before its Mac lists it
        var stale: Bool
        let cwd: String?
        /// #3172: nil when the host did not say, said another word, or is stale (what it was is not what it is).
        var state: AgentState? = nil
        var agent: AgentKind? = nil
        // #3189: the rest of what its host says, read by AgentRemoteList; nil: not said, or not in its limits.
        /// The title of what runs in it, as drawn.
        var harness: String? = nil
        /// Epoch seconds by the host's clock, above 0; only ever compared and subtracted. #3191 and #3192 (P3, P4) use it by `age`.
        var activity: TimeInterval? = nil
        /// #3192 (P4) draws the counts (0...9,999), the pull requests of `meta`, the model and the effort. A stale row keeps
        /// its counts here: they were of then, so they are not drawn.
        var agents: Int? = nil
        var shells: Int? = nil
        var questions: Int? = nil
        var meta: DchSessionMeta? = nil
        /// The short name, as drawn.
        var model: String? = nil
        var effort: String? = nil
        /// #3191 (P3) places it under its agent, a session of the same host.
        var block: DchListRow.Block? = nil
        /// #3191 (P3) places it by this; #3190 (P2) writes a renamed group's new name into it.
        var group: InGroup = .notSaid
        /// #3290: the group set for it by hand; `ungrouped`: none, its place is by pattern.
        var manual: InGroup = .notSaid
        /// #3308: the row kept with the last picture of a session that ended.
        var ended = false
        /// #3285: its host says that Claude is in front there (true) or not; nil: not said, so nothing is typed. A stale row has neither.
        var claudeForeground: Bool? = nil
        /// #3285: why it is in its state, one clean line (DchListRow.line).
        var stateReason: String? = nil
        /// #3294: what its host says it used, for the agents map alone (as AgentSession.usage).
        var usage: DchListRow.Usage? = nil
        /// #3189: its host's word on its group; a host that says nothing is not one that says "none".
        enum InGroup: Equatable, Sendable { case notSaid, ungrouped, named(String) }
        /// #3189: a local row's steps: the alias, else the harness title, else the name.
        /// #3190: an alias with nothing to see is none.
        var title: String {
            OutsideText.shown(alias).trimmingCharacters(in: .whitespaces).isEmpty ? harness ?? name : alias
        }
        /// #3190 (P2): this row once its host stopped answering: the state goes, the rest is what it said last.
        var asStale: Remote { var r = self; (r.stale, r.state, r.claudeForeground, r.stateReason) = (true, nil, nil, nil); return r }
        /// #3172, #3191: it waits for the person, by a local row's rule: blocked or done (a stale one has no state).
        var needsYou: Bool { state == .blocked || state == .done }
        /// A state word dch documents, else nil: never idle for a word this build does not know (AgentState(dch:) reads those as idle).
        static func state(_ word: String?) -> AgentState? {
            guard let word, ["working", "idle", "blocked", "done"].contains(word) else { return nil }
            return AgentState(dch: word)
        }
    }

    /// #1324 (a): one `dch --history --json --remote` record that carries a "host" key, keyed AgentSessionKey("@" + host,
    /// name) (step A's remote key), so it never meets a local record; `stale` is dch's two-minute cache of a quiet host.
    struct RemoteRecord: Equatable {
        let record: DchHistoryRecord
        let stale: Bool
        var host: String { String(record.key.dir.dropFirst()) }
    }

    struct Row: Identifiable, Equatable {
        let id: RowID
        let title: String
        /// nil for a History row.
        let state: AgentState?
        /// "Needs input", "Working", "Stopping…"; "Ended · exit 1" on a History row. #1115: the counts are fields.
        var detail: String
        /// "4m", "now" under a minute; "" for an unknown time and on a working row (#1114). #1634: `reaged` rewrites it.
        var age: String
        /// Open PR labels the island shows ("repo#12"), and "+N" past two.
        let prs: [String]
        /// Every open PR shown (the chips' fallback when they do not fit).
        var prCount = 0
        /// #1289 (G5): the shown chips' values (label, help, allowlisted url); "+N" has none.
        var prLinks: [AgentIsland.PRChip] = []
        /// #1115: live subagents and merged PRs, drawn as symbol plus number; 0 (none, or the detail is off) draws nothing.
        var agents = 0
        var merged = 0
        /// #1558: the session's Claude's running shells (dch's `shells`, newest first); [] draws nothing.
        var shells: [DchShell] = []
        /// #3192: the shells of a remote row, whose host sends only their number; 0 on every other row.
        var shellCount = 0
        /// #2138: the session's open questions (dch's `questions`); 0 (none, unknown, or the detail is off) draws nothing.
        var questions = 0
        var session: AgentSession?
        var record: DchHistoryRecord?
        /// #836: a row from another machine; nil for local and History rows.
        var remote: Remote?
        /// #1324: a remote History row's host (its badge); its record is keyed "@" + host, as step A's remote key.
        var host: String?
        /// #3172: the badge's name of the row's Mac (`hostNames`); nil for a local row.
        var hostName: String?
        /// #1203: a live Claude session's row (it has a transcript) keeps the model slot, with or without a value;
        /// Codex, shell and History rows have none.
        var modelSlot = false
        /// #1203: the short name of the last answer's model ("Opus 4.7") and its effort word; effort only with a model.
        var model: String?
        var effort: String?
        /// #3172: it waits for the person, on this Mac or another.
        var needsYou: Bool { session.map(AgentSidebar.needsYou) ?? remote?.needsYou ?? false }
        /// #2002 (gap 3): the live row's agent marker (#3172: a remote one's too); nil for a shell and History rows.
        var agentKind: AgentKind?
        /// #2790: this row is a block drawn under its agent (`nested`); nil for every other row, a block with no agent too.
        var block: BlockChild?

        /// #1203: "Opus 4.7 · high", "Opus 4.7", or "" when the model is unknown.
        var modelText: String { model.map { m in effort.map { "\(m) · \($0)" } ?? m } ?? "" }
        /// #1203: "model Opus 4.7, effort high", "model Opus 4.7", or nil when unknown.
        var modelWords: String? { model.map { m in "model \(m)" + (effort.map { ", effort \($0)" } ?? "") } }

        /// #1115: the groups beside the state text, agents, shells (#1558), open questions (#2138) then merged; a count of 0 is left out.
        var counts: [(Count, Int)] {
            [(Count.agents, agents), (Count.shells, remote == nil ? shells.count : shellCount), (Count.questions, questions), (Count.merged, merged)].filter { $0.1 > 0 }
        }
        /// #1558: the shells group's help, the list itself (AgentSidebar.shellList); the others read their words.
        var countHelp: [Count: String] { shells.isEmpty ? [:] : [.shells: AgentSidebar.shellList(shells)] }
        /// The counts in words for VoiceOver, the open PRs too (whether their chips or their count shows).
        var countWords: [String] { (counts + (prCount > 0 ? [(Count.open, prCount)] : [])).map { $0.0.words($0.1) } }
    }

    /// #2790: a block's row under its agent. `own`: the section is its own group's, so the group's
    /// "\u{22EF}" reaches it, as it does with the switch off; false in every other section (its agent brought it there).
    struct BlockChild: Equatable {
        let type: String, agent: String, own: Bool
        static let symbol = "square.split.2x1"
        /// What VoiceOver says first.
        var words: String { "Block, \(type), of \(agent)" }
    }

    /// #1115: a count drawn as an SF Symbol plus a number (they follow the theme colour and the UI scale; an
    /// emoji does not); VoiceOver and the help read the words.
    enum Count: CaseIterable {
        case agents, merged, open, shells, questions

        var symbol: String {
            switch self {
            case .agents: "person.2"
            case .merged: "arrow.triangle.merge"
            case .open: "arrow.triangle.pull"
            case .shells: "terminal"
            case .questions: "questionmark.bubble"   // #2138
            }
        }

        /// "2 agents", "192 merged pull requests", "1 open pull request"; "99999+" above 99999, as drawn.
        func words(_ n: Int) -> String {
            let noun = switch self {
            case .agents: "agent"
            case .merged: "merged pull request"
            case .open: "open pull request"
            case .shells: "running shell"
            case .questions: "open question"
            }
            return "\(AgentIsland.count(n)) \(noun)\(n == 1 ? "" : "s")"
        }
    }

    struct Section: Identifiable, Equatable {
        let title: String
        let rows: [Row]
        /// #1759: the fold and drawn-items key: the title, a group's `groupFold(id)` (a rename keeps it, two groups never share it).
        let id: String
        /// #2422: History while its filter has text: every record it could list (each name's newest, the live ones out,
        /// uncapped, local and every host's), the header's "N of M"; nil for every other section and an empty filter.
        let total: Int?
        /// #2811: a block drawn under its agent here is blocked; its folded header says so. Set by `nesting` alone, so a
        /// list with no block reads no row for it.
        let blockWaits: Bool
        /// #3191 (P3): "#RRGGBB", the colour of a group that only other Macs have, from its host; nil for every other section.
        let farColor: String?
        init(title: String, rows: [Row], id: String? = nil, total: Int? = nil, blockWaits: Bool = false, farColor: String? = nil) {
            self.title = title; self.rows = rows; self.id = id ?? title; self.total = total; self.blockWaits = blockWaits
            self.farColor = farColor
        }
    }

    /// #1342: one drawn sidebar row. #1820: pairs are gone, so an item is always one row; `rows` keeps the drawn list's
    /// shape (numbers, scroll targets).
    struct Item: Identifiable, Equatable {
        let id: RowID
        let rows: [Row]
    }

    /// #1342: the drawn rows of each section, by id (#1759: a group section's is its fold key): one item per row.
    static func items(_ sections: [Section]) -> [String: [Item]] {
        Dictionary(sections.map { s in (s.id, s.rows.map { Item(id: $0.id, rows: [$0]) }) }) { a, _ in a }
    }


    /// #1558: the shells chip's list, every text through OutsideText.shown: "2 running shells", then by owner (main first,
    /// then each subagent in dch's order under its description, else its id, then the shells dch could not place), each
    /// shell's command with its description as the line below, newest first as dch gives them. One group: no group headers.
    /// #2089: a Claude Code Monitor task's line reads "Monitor: " before its command.
    static func shellList(_ shells: [DchShell], max: Int = 20) -> String {
        var order: [String??] = [], groups: [String??: [DchShell]] = [:], names: [String: String] = [:]
        for sh in shells.prefix(max) {
            if groups[sh.agent] == nil { order.append(sh.agent) }
            groups[sh.agent, default: []].append(sh)
            if case let .some(.some(a)) = sh.agent, names[a] == nil, let d = sh.agentDescription { names[a] = d }
        }
        // main first, the unplaced last, the subagents between in their first-seen order
        func rank(_ a: String??) -> Int {
            switch a { case .some(.none): 0; case .some(.some): 1; case nil: 2 }
        }
        order = (0...2).flatMap { r in order.filter { rank($0) == r } }
        var lines = [Count.shells.words(shells.count)]
        for owner in order {
            if order.count > 1 {
                switch owner {
                case .some(.none): lines.append("Main conversation")
                case let .some(.some(a)): lines.append("Agent: " + OutsideText.shown(names[a] ?? a, max: 80))
                case nil: lines.append("Owner unknown")
                }
            }
            for sh in groups[owner] ?? [] {
                lines.append("  " + (sh.monitor ? "Monitor: " : "") + OutsideText.shown(sh.command))
                if let d = sh.description { lines.append("    " + OutsideText.shown(d, max: 80)) }
            }
        }
        if shells.count > max { lines.append("and \(shells.count - max) more") }
        return lines.joined(separator: "\n")
    }

    static let needsYouTitle = "Needs you"
    static let otherMachinesTitle = "Other machines"   // #836
    /// #828: the sections a header click folds away. Needs you never folds: it is the list of
    /// sessions waiting on the human.
    static let collapsible: Set<String> = ["Sessions", "Other machines", "History", "Layouts"]   // #901 B3 step 4b: Layouts
    /// #1759: a session group's section folds by its id, never its name; the stored fold set keeps this string form.
    static func groupFold(_ id: String) -> String { "group:" + id }
    /// #3191 (P3): a section of a group that only other Macs have, by its name (two hosts have two ids for one name). Never
    /// `group:`, which is what gives a section its menu, its drop target and its rename field.
    static func farGroupFold(_ name: String) -> String { "farGroup:" + SessionGroup.nameKey(name) }
    /// #2060: a group section's live sessions, the rows its header's "\u{22EF}" acts on; nil for any other section.
    /// #2790: not a block that only its agent brought into the section.
    static func groupSessions(_ section: Section) -> [AgentSession]? {
        section.id.hasPrefix("group:") ? section.rows.filter { $0.block?.own != false }.compactMap(\.session) : nil
    }
    /// #3191: a group of this Mac whose section also holds sessions of other Macs: its menu acts on none of them and says so.
    static func holdsFar(_ section: Section) -> Bool {
        section.id.hasPrefix("group:") && section.rows.contains { $0.remote != nil }
    }
    /// #2061: a group section's colour (`colors`: AgentWindowModel.groupColors); nil for any other section.
    /// #3191: a group that only other Macs have: its host's colour, if it sent one.
    static func groupColor(_ section: Section, _ colors: [String: String]) -> Color? {
        if let far = section.farColor { return Color(hex: far) }
        guard section.id.hasPrefix("group:") else { return nil }
        return colors[String(section.id.dropFirst("group:".count))].flatMap { Color(hex: $0) }
    }
    /// #2106: the sidebar draws a section's header (Full mode) when it has rows, or for a group's (an empty one included).
    /// #2422: History while filtering too, with no match (its "No match" line sits under the header).
    static func drawsHeader(_ section: Section, items: Int) -> Bool {
        items > 0 || groupSessions(section) != nil || section.total != nil || isFarGroup(section.id)   // #3379: empty only while its field is open
    }
    /// #1759: what a header click folds: a fixed title above or any group's section.
    static func folds(_ id: String) -> Bool { collapsible.contains(id) || id.hasPrefix("group:") || isFarGroup(id) }
    /// #3191: `farGroupFold`'s form.
    static func isFarGroup(_ id: String) -> Bool { id.hasPrefix("farGroup:") }

    /// Waiting for the human: blocked on a prompt, or done (the turn is over and the
    /// next message is theirs). Working and idle sessions are not.
    static func needsYou(_ s: AgentSession) -> Bool { s.state == .blocked || s.state == .done }

    /// "Needs you" first (blocked before done, newest first), then the island's own
    /// Sessions / Sidekicks split in its sort order, then History. A session sits in
    /// one group only; empty sections are left out, but for a session group's (#2106: every group shows, with its
    /// "\u{22EF}", unless `hideEmptyGroups`).
    /// #829 G0: `actions` are the island's row texts; a running one replaces the state word.
    /// #3191: `remote` rows stand where a local one would (`placed`), in one order with the local ones; `remoteHosts`: the
    /// hosts' groups, for the sections of groups this Mac does not have. `groupTabs` off: no groups here, so none of theirs.
    static func sections(sessions: [AgentSession], history: [DchHistoryRecord], sort: AgentIslandSort,
                         groups: [SessionGroup], details: AgentIslandRowDetails, now: TimeInterval,
                         actions: [AgentSessionKey: String] = [:], remote: [Remote] = [],
                         remoteHosts: [AgentRemoteList.Host] = [], remoteHistory: [RemoteRecord] = [], hideEmptyGroups: Bool = false,
                         historyQuery: String = "", blocks: Bool = false, groupTabs: Bool = true,
                         farActions: [AgentSessionKey: String] = [:]) -> [Section] {
        // #2790: the blocks with a listed agent come out before the split, so nothing below places an agent by them.
        let all = sessions, pulled = blocks && all.contains { $0.block != nil } ? nested(all) : nil
        let sessions = pulled?.rest ?? all
        let needs = sessions.filter(needsYou).sorted(by: before)
        let rest = AgentIsland.split(AgentIsland.sorted(sessions.filter { !needsYou($0) }, by: sort), groups: groups)
        var out: [Section] = []
        func add(_ title: String, _ rows: [Row], id: String? = nil) { if !rows.isEmpty { out.append(Section(title: title, rows: rows, id: id)) } }
        let live = { (s: AgentSession) in row(s, details: details, now: now, action: actions[s.key]) }
        let names = hostNames(Set(remote.map(\.host)).union(remoteHistory.map(\.host)))
        // #3191: the other Macs' rows; no such row: nothing below differs from a list of this Mac alone.
        let farPulled = blocks && remote.contains { $0.block != nil } ? nested(remote) : nil
        let far = placed(farPulled?.rest ?? remote, groups: groups, hosts: remoteHosts, groupTabs: groupTabs)
        let liveFarRow = { (r: Remote) -> Row in
            row(r, details: details, now: now, names: names, action: farActions[key(r)])
        }
        func mixed(_ here: [AgentSession], _ there: [Remote], by order: AgentIslandSort) -> [Row] {
            there.isEmpty ? here.map(live) : (here.map(live) + there.map(liveFarRow)).sorted { inOrder($0, $1, by: order) }
        }
        add(needsYouTitle, mixed(needs, far.needs, by: .activity))
        add("Sessions", mixed(rest.primary, far.sessions, by: sort))
        // #1757: one section per group, in order. #2106: an empty one too (its header and "\u{22EF}"), unless hideEmptyGroups.
        // #3191: one that holds only other Macs' sessions is not empty.
        for (i, g) in rest.groups.enumerated() where !(hideEmptyGroups && g.sessions.isEmpty && far.here[i] == nil) {
            out.append(Section(title: g.group.name, rows: mixed(g.sessions, far.here[i] ?? [], by: sort), id: groupFold(g.group.id)))
        }
        if let pulled { out = nesting(out, pulled.children, groups: groups, row: live) }   // #2790
        // #3191: the groups only other Macs have, never empty.
        for g in far.groups {
            out.append(Section(title: g.title, rows: mixed([], g.rows, by: sort), id: farGroupFold(g.name), farColor: g.color))
        }
        // #836: grouped under their host (host, then name); #3191: the rows whose host does not say their group.
        add(otherMachinesTitle, far.other.map(liveFarRow))
        if let farPulled { out = nesting(out, farPulled.children, row: liveFarRow) }
        // #1324 (a): after the local records (unchanged), each host's, capped per host as dch's picker does (50 names).
        let stale = Set(remoteHistory.filter(\.stale).map(\.record.id))
        // R1364-s1: a name live on a host hides that host's records only (the key carries "@" + host).
        let liveFar = Set(remote.map { AgentSessionKey(dir: "@" + $0.host, name: $0.name) })
        // #2422: a filter's text keeps each name's newest record that matches, BEFORE the cap (an old record past it is
        // found), then caps as before; `total` counts what the History could list with no filter and no cap.
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let liveHere = Set(all.map(\.key))
        var total = 0
        func shown(_ records: [DchHistoryRecord], host: String?, live: Set<AgentSessionKey>) -> [DchHistoryRecord] {
            guard !query.isEmpty else { return AgentIsland.cappedHistory(records, live: live) }
            let newest = AgentIsland.newestPerName(records).filter { !live.contains($0.key) }
            total += newest.count
            let kept = newest.filter { AgentIsland.historyMatches($0, host: host, query: query) }
            return AgentIsland.cappedHistory(kept, live: live)
        }
        let farHistory = Dictionary(grouping: remoteHistory, by: \.host).sorted { $0.key < $1.key }
            .flatMap { shown($0.value.map(\.record), host: $0.key, live: liveFar) }
            .map { row($0, now: now, stale: stale.contains($0.id), action: actions[$0.id], names: names) }
        let rows = shown(history, host: nil, live: liveHere).map { row($0, now: now) } + farHistory
        if query.isEmpty { add("History", rows) } else if total > 0 { out.append(Section(title: "History", rows: rows, total: total)) }
        return out
    }

    /// #2790: `children`: each block whose `beside` names a listed session of its own dir that is no block, by that agent,
    /// in name order; `rest`: every other session in the order given (a block with no agent is an ordinary row).
    static func nested(_ sessions: [AgentSession]) -> (rest: [AgentSession], children: [AgentSessionKey: [AgentSession]]) {
        let agents = Set(sessions.lazy.filter { $0.block == nil }.map(\.key))
        var rest: [AgentSession] = [], children: [AgentSessionKey: [AgentSession]] = [:]
        for s in sessions {
            if let b = s.block, case let agent = AgentSessionKey(dir: s.key.dir, name: b.beside), agents.contains(agent) {
                children[agent, default: []].append(s)
            } else {
                rest.append(s)
            }
        }
        return (rest, children.mapValues { AgentIsland.sorted($0, by: .name) })
    }

    /// #2790: the live sections with each agent's blocks directly after its row, whatever section that is.
    static func nesting(_ sections: [Section], _ children: [AgentSessionKey: [AgentSession]], groups: [SessionGroup],
                        row: (AgentSession) -> Row) -> [Section] {
        // Where each block would be on its own, for BlockChild.own (a group's menu only; Needs you has none).
        var home: [AgentSessionKey: String] = [:]
        for g in AgentIsland.split(children.values.flatMap { $0 }.filter { !needsYou($0) }, groups: groups).groups {
            for s in g.sessions { home[s.key] = groupFold(g.group.id) }
        }
        return sections.map { section in
            let rows = section.rows.flatMap { r -> [Row] in
                guard let key = r.session?.key, let blocks = children[key] else { return [r] }
                return [r] + blocks.map { child(row($0), of: OutsideText.shown(r.title, max: DchListRow.Block.maxText), own: home[$0.key] == section.id) }
            }
            return Section(title: section.title, rows: rows, id: section.id, total: section.total,
                           blockWaits: rows.contains { $0.block != nil && $0.state == .blocked }, farColor: section.farColor)   // #2811
        }
    }

    /// #2811: the title of a block's row under its agent, and of all that reads that row (the pane title, its switcher, a
    /// layout's name): the alias a rename gave the session, else the block's own title, else the session's. An alias that
    /// is the harness title is no rename: DchCommand.parseListJSON fills an empty one with it (QA q1971).
    static func blockTitle(_ s: AgentSession) -> String {
        guard s.alias.isEmpty || s.alias == s.harness, let own = s.block?.title, !own.isEmpty else { return s.title }
        return own
    }

    /// #2790: a block's ordinary row as its agent's child: `blockTitle`, its own state, text and age; no model slot,
    /// agent marker, counts or PR chips.
    static func child(_ r: Row, of agent: String, own: Bool) -> Row {
        guard let s = r.session, let b = s.block else { return r }
        return Row(id: r.id, title: blockTitle(s), state: r.state, detail: r.detail, age: r.age, prs: [],
                   session: r.session, block: BlockChild(type: b.type, agent: agent, own: own))
    }

    /// #3191: where the rows of other Macs stand, each list by host, then name.
    struct FarPlaces {
        /// A group no group here has the name of: as its first host names it, the first colour a host gave it.
        struct Group { let name: String, title: String; var color: String?; let rows: [Remote] }
        var needs: [Remote] = [], sessions: [Remote] = [], other: [Remote] = []
        /// By the place in this Mac's `groups`.
        var here: [Int: [Remote]] = [:]
        /// Hosts A to Z, each host's groups in its order, then those its rows alone name, A to Z.
        var groups: [Group] = []
    }

    /// #3191: a waiting row: Needs you. Else by its host's word on its group: this Mac's group of that name, whatever the
    /// case (as AgentIsland.split); a group only other Macs have; none: Sessions, and every named one too with `groupTabs`
    /// off here; no word: Other machines. This Mac's patterns are never tried on it.
    /// #3300: `needsFirst` false: the island's, which has no Needs you: a waiting row stands where it would else.
    static func placed(_ remote: [Remote], groups: [SessionGroup], hosts: [AgentRemoteList.Host], groupTabs: Bool,
                       needsFirst: Bool = true) -> FarPlaces {
        var out = FarPlaces()
        guard !remote.isEmpty else { return out }
        var index: [String: Int] = [:], far: [String: [Remote]] = [:]
        for (i, g) in groups.enumerated() where index[SessionGroup.nameKey(g.name)] == nil { index[SessionGroup.nameKey(g.name)] = i }
        for r in remote.sorted(by: { ($0.host, $0.name) < ($1.host, $1.name) }) {
            if needsFirst, r.needsYou { out.needs.append(r); continue }
            switch r.group {
            case .notSaid: out.other.append(r)
            case .ungrouped: out.sessions.append(r)
            case .named(let name):
                let key = SessionGroup.nameKey(name)
                if !groupTabs { out.sessions.append(r) } else if let i = index[key] { out.here[i, default: []].append(r) } else { far[key, default: []].append(r) }
            }
        }
        guard !far.isEmpty else { return out }
        var at: [String: Int] = [:]
        func take(_ g: AgentRemoteList.Group) {
            if let i = at[g.key] {
                if out.groups[i].color == nil { out.groups[i].color = g.color }
            } else if let rows = far[g.key] {
                at[g.key] = out.groups.count
                out.groups.append(FarPlaces.Group(name: g.name, title: g.title, color: g.color, rows: rows))
            }
        }
        // By the host's name, so who answered first changes neither place nor colour.
        let said = Dictionary(hosts.map { ($0.host, $0.groups ?? []) }, uniquingKeysWith: { a, _ in a })
        var named: [String: Set<String>] = [:]
        for r in far.values.joined() { if case .named(let name) = r.group { named[r.host, default: []].insert(name) } }
        for host in Set(said.keys).union(named.keys).sorted() {
            said[host]?.forEach(take)
            for name in (named[host] ?? []).sorted(by: { (SessionGroup.nameKey($0), $0) < (SessionGroup.nameKey($1), $1) }) {
                take(AgentRemoteList.Group(id: nil, name: name, color: nil))
            }
        }
        return out
    }

    /// #3191: `nested` for other Macs' rows: a block goes under a listed session of ITS host that is no block.
    static func nested(_ remote: [Remote]) -> (rest: [Remote], children: [AgentSessionKey: [Remote]]) {
        let agents = Set(remote.lazy.filter { $0.block == nil }.map { key($0) })
        var rest: [Remote] = [], children: [AgentSessionKey: [Remote]] = [:]
        for r in remote {
            if let b = r.block, case let agent = AgentSessionKey(dir: "@" + r.host, name: b.beside), agents.contains(agent) {
                children[agent, default: []].append(r)
            } else {
                rest.append(r)
            }
        }
        return (rest, children)
    }

    /// #3191: `nesting` for other Macs' rows, in name order; the local children keep their places.
    static func nesting(_ sections: [Section], _ children: [AgentSessionKey: [Remote]], row: (Remote) -> Row) -> [Section] {
        sections.map { section in
            var waits = section.blockWaits
            let rows = section.rows.flatMap { r -> [Row] in
                guard let agent = r.remote, let blocks = children[key(agent)] else { return [r] }
                let under = blocks.map(row).sorted { inOrder($0, $1, by: .name) }
                    .map { child($0, ofFar: OutsideText.shown(r.title, max: DchListRow.Block.maxText)) }
                if under.contains(where: { $0.state == .blocked }) { waits = true }
                return [r] + under
            }
            return Section(title: section.title, rows: rows, id: section.id, total: section.total, blockWaits: waits, farColor: section.farColor)
        }
    }

    /// #3191: `child` for another Mac's block: the same parts, plus its Mac. `own` false: no group menu reaches it.
    static func child(_ r: Row, ofFar agent: String) -> Row {
        guard let x = r.remote, let b = x.block else { return r }
        // blockTitle's rule: an alias that is the harness title is no rename.
        let title = (x.alias.isEmpty || x.alias == x.harness) && !b.title.isEmpty ? b.title : r.title
        return Row(id: r.id, title: title, state: r.state, detail: r.detail, age: r.age, prs: [], remote: x, hostName: r.hostName,
                   block: BlockChild(type: b.type, agent: agent, own: false))
    }

    /// #3191: one order for live rows of this Mac and of others. `.activity`: `before`'s, an unknown state (a stale row's too)
    /// after idle and an unknown time last in its state; `.name`: AgentIsland.sorted's, the host in the dir's place.
    static func inOrder(_ a: Row, _ b: Row, by order: AgentIslandSort) -> Bool {
        if order == .activity, let x = a.session, let y = b.session { return before(x, y) }
        func place(_ r: Row) -> (title: String, state: Int, activity: TimeInterval, key: AgentSessionKey) {
            if let s = r.session { return (s.title, s.state.rawValue, s.activity, s.key) }
            guard let x = r.remote else { return (r.title, .max, 0, AgentSessionKey(dir: "", name: r.title)) }
            return (x.title, x.state?.rawValue ?? .max, x.activity ?? 0, key(x))
        }
        let x = place(a), y = place(b)
        switch order {
        case .activity:
            if x.state != y.state { return x.state < y.state }
            if x.activity != y.activity { return x.activity > y.activity }
        case .name:
            let c = x.title.localizedStandardCompare(y.title)
            if c != .orderedSame { return c == .orderedAscending }
        }
        return (x.key.name, x.key.dir) < (y.key.name, y.key.dir)
    }

    /// Needs you's order, and AgentIsland.sorted's `.activity` one: state, newest activity, then name and dir.
    static func before(_ a: AgentSession, _ b: AgentSession) -> Bool {
        if a.state != b.state { return a.state < b.state }
        if a.activity != b.activity { return a.activity > b.activity }
        return (a.key.name, a.key.dir) < (b.key.name, b.key.dir)
    }

    /// #1634: `sections` again for a list where only activity (or the clock) moved: each live row takes its session and
    /// age from `sessions`, a History row its age at `now`; nothing else is rebuilt. nil (build afresh): a live row's
    /// session is not in `sessions`. #2509: where the new activity orders two neighbouring live rows the other way (Needs
    /// you, and Sessions / Sidekicks / groups under `.activity`; `.name` never reads activity), that section's rows are
    /// sorted again by `before`, the order `sections` gives them (membership never moves on activity: it is state, group
    /// and pattern); nil (build) when such a section holds a row with no session or two rows that tie (a key twice).
    /// #2790: a block under its agent is no part of that order: it goes back behind its agent's row wherever that lands, in
    /// the order it had (by name, which activity never moves).
    /// #3191: `remote`: the remote rows with their new times, aged and ordered as the live ones (`inOrder`); nil too when a
    /// remote row is not in it. Other machines keeps its order, host then name.
    static func reaged(_ sections: [Section], sessions: [AgentSession], remote: [Remote] = [], sort: AgentIslandSort,
                       now: TimeInterval) -> [Section]? {
        let live = Dictionary(sessions.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let far = Dictionary(remote.map { (RowID.remote(host: $0.host, name: $0.name), $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Section] = []
        for section in sections {
            let ordered = section.id == needsYouTitle || (sort == .activity && section.id != otherMachinesTitle)
            var rows: [Row] = [], turned = false, blocks: [RowID: [Row]] = [:]
            for var r in section.rows {
                if r.remote != nil {   // #3191
                    guard let x = far[r.id] else { return nil }
                    (r.remote, r.age) = (x, age(of: x, now: now))
                    if r.block != nil {
                        guard let agent = rows.last?.id else { return nil }
                        blocks[agent, default: []].append(r)
                        continue
                    }
                    if ordered, let p = rows.last, !inOrder(p, r, by: .activity) { turned = true }
                    rows.append(r)
                    continue
                }
                if let k = r.session?.key {
                    guard let s = live[k] else { return nil }
                    if r.block != nil {   // #2790: `rows` holds no block, so its last is the agent
                        guard let agent = rows.last?.id else { return nil }
                        (r.session, r.age) = (s, AgentIsland.age(of: s, now: now))
                        blocks[agent, default: []].append(r)
                        continue
                    }
                    r.session = s
                    r.age = AgentIsland.age(of: s, now: now)
                    if ordered, let p = rows.last, !inOrder(p, r, by: .activity) { turned = true }
                } else if let rec = r.record {
                    r.age = rec.lastSeen > 0 ? AgentIsland.age(now - rec.lastSeen) : ""
                }
                rows.append(r)
            }
            if turned {
                guard rows.allSatisfy({ $0.session != nil || $0.remote != nil }) else { return nil }
                rows.sort { inOrder($0, $1, by: .activity) }
                guard zip(rows, rows.dropFirst()).allSatisfy({ inOrder($0, $1, by: .activity) }) else { return nil }
            }
            if !blocks.isEmpty { rows = rows.flatMap { [$0] + (blocks[$0.id] ?? []) } }   // #2790
            out.append(Section(title: section.title, rows: rows, id: section.id, total: section.total,
                               blockWaits: section.blockWaits, farColor: section.farColor))   // #2811: a state never moves here
        }
        return out
    }

    /// #1519: the model label a live row draws (nil: no Claude transcript, or no model read yet); the phone list shares it.
    static func modelLabel(_ s: AgentSession) -> String? {
        s.transcriptPath != nil || s.modelCarried > 0 ? s.model.map(AgentModelEffort.shortName) : nil
    }

    static func row(_ s: AgentSession, details: AgentIslandRowDetails, now: TimeInterval, action: String? = nil) -> Row {
        // #829 G0: "Stopping…", "Pausing…" while a Restart or Stop runs (from the island or the window).
        let (chips, more) = AgentIsland.prChips(s.meta, show: details, budget: .infinity)
        let prs = chips.prefix(2).map(\.label) + (chips.count + more > 2 ? ["+\(chips.count + more - 2)"] : [])
        // dch's agents is an unclamped Int (DchCommand.parseListJSON); merged is clamped by DchSessionMeta.count.
        // #1203: only a Claude session has a transcript (dch sets the path with a Claude only); the effort only with a model.
        // #1267: or a label carried over an answer with no mapping (display only).
        let claude = s.transcriptPath != nil || s.modelCarried > 0, model = modelLabel(s)
        return Row(id: .live(s.key), title: s.title, state: s.state, detail: AgentIsland.stateText(s, action: action),
                   age: AgentIsland.age(of: s, now: now), prs: prs, prCount: chips.count + more, prLinks: Array(chips.prefix(2)),
                   agents: details.agents ? max(0, s.agents) : 0, merged: details.merged ? max(0, s.meta?.merged ?? 0) : 0,
                   shells: details.shells ? s.shells : [], questions: details.questions ? s.questions ?? 0 : 0, session: s, modelSlot: claude, model: model, effort: model == nil ? nil : s.effort,
                   agentKind: AgentKind.of(s))
    }

    static func row(_ r: DchHistoryRecord, now: TimeInterval) -> Row {
        Row(id: .history(r.id), title: r.title, state: nil, detail: "Ended · " + AgentIsland.endLabel(r.end),
            age: r.lastSeen > 0 ? AgentIsland.age(now - r.lastSeen) : "", prs: [], record: r)
    }

    /// #1324 (a): a remote record's row: the local row's text (its Resume's text while one runs or after), the host's badge.
    static func row(_ r: DchHistoryRecord, now: TimeInterval, stale: Bool, action: String?, names: [String: String] = [:]) -> Row {
        let host = String(r.key.dir.dropFirst())
        return Row(id: .history(r.id), title: OutsideText.shown(r.title), state: nil,   // #1330 (R836-q2)
            detail: action.map { OutsideText.shown($0) } ?? (stale ? "Stale \u{00B7} " : "") + "Ended \u{00B7} " + AgentIsland.endLabel(r.end),
            age: r.lastSeen > 0 ? AgentIsland.age(now - r.lastSeen) : "", prs: [], record: r,
            host: host, hostName: names[host])
    }

    /// #3172: the state and agent its host said, drawn by a local row's own code; a stale row says so and an unknown state
    /// says nothing. No island session behind it (`session` nil: nothing here answers it). `names`: hostNames.
    /// #3192: the counts, chips, model, effort and age by the rules and Row details of a local row (above). A stale row has no
    /// counts of now (they were of then); its pull requests, model and age stay. `modelSlot` only with something to put in it.
    /// #3283: `action`: what Rename, Stop or End says; the row draws a running one, as a local row does (stateText).
    static func row(_ r: Remote, details: AgentIslandRowDetails = .all, now: TimeInterval = 0, names: [String: String] = [:],
                    action: String? = nil) -> Row {
        let (chips, more) = AgentIsland.prChips(r.meta, show: details, budget: .infinity)
        let prs = chips.prefix(2).map(\.label) + (chips.count + more > 2 ? ["+\(chips.count + more - 2)"] : [])
        func live(_ n: Int?, _ on: Bool) -> Int { on && !r.stale ? n ?? 0 : 0 }
        // #1330 (R836-q2): outside text, drawn as the layout names are; the id keeps the raw host and name (argv).
        return Row(id: .remote(host: r.host, name: r.name), title: OutsideText.shown(r.title), state: r.state,
                   detail: AgentRemoteActions.rowWords(action) ?? (r.stale ? "Stale" : r.state?.label ?? ""), age: age(of: r, now: now),
                   prs: prs, prCount: chips.count + more,
                   prLinks: Array(chips.prefix(2)), agents: live(r.agents, details.agents), merged: details.merged ? max(0, r.meta?.merged ?? 0) : 0,
                   shellCount: live(r.shells, details.shells), questions: live(r.questions, details.questions), remote: r,
                   hostName: names[r.host], modelSlot: r.model != nil || r.effort != nil, model: r.model, effort: r.effort,
                   agentKind: r.agent)
    }

    /// #3189, for #3191 and #3192 (P3, P4): a local row's age rule by this Mac's clock: none while it works or with no time
    /// said; a stale one has no state, so it shows the age of its last output.
    static func age(of r: Remote, now: TimeInterval) -> String {
        r.state == .working ? "" : r.activity.map { AgentIsland.age(now - $0) } ?? ""
    }

    /// #1330 (R836-q2): a host from dch is outside text, whole (remoteOK takes at most 256 bytes); argv and keys keep it raw.
    static func hostLabel(_ host: String) -> String { OutsideText.shown(host, max: 256) }

    /// #3172: a host as its badge names it: without its domain (and an ssh user); an IP address has none and stays whole.
    static func shortHost(_ host: String) -> String {
        let whole = hostLabel(host)
        let name = whole.split(separator: "@").last.map(String.init) ?? whole
        guard !name.contains(":"), name.contains(where: \.isLetter), let label = name.split(separator: ".").first else { return name }
        return String(label)
    }

    /// #3172: each host's badge name; hosts whose short names are the same (whatever the case) keep their whole names.
    static func hostNames(_ hosts: Set<String>) -> [String: String] {
        let same = Dictionary(grouping: hosts) { shortHost($0).lowercased() }
        return Dictionary(uniqueKeysWithValues: hosts.map { h in
            let short = shortHost(h)
            return (h, (same[short.lowercased()]?.count ?? 1) > 1 ? hostLabel(h) : short)
        })
    }

    /// #3172: a remote session's key in the window's own maps (needs, working): "@" + host, never a local one's.
    static func key(_ r: Remote) -> AgentSessionKey { AgentSessionKey(dir: "@" + r.host, name: r.name) }

    /// #836: a name or host Prosper passes on: not empty, at most 256 bytes, no leading "-" (dch would read a flag),
    /// no C0 control or DEL.
    static func remoteOK(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 256 && !s.hasPrefix("-") && !s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }

    /// #1324 (a): the records of `dch --history --json --remote` that carry a "host" (the local ones, without, are the
    /// island's), each read by the island's own parseHistory under the dir "@" + host. nil when the bytes are not a JSON
    /// array (a timed-out or failed call): the caller keeps what it had. A host, name or file that remoteOK refuses is
    /// left out, as is a second record of the same host and id. Per host as cappedHistory orders it (#1347: pinned, then A to Z).
    static func parseRemoteHistory(_ data: Data) -> [RemoteRecord]? {
        guard !data.isEmpty, let rows = JSONDepth.object(data) as? [[String: Any]] else { return nil }
        var seen = Set<AgentSessionKey>()
        return rows.compactMap { o -> RemoteRecord? in
            guard let host = o["host"] as? String, let name = o["name"] as? String, remoteOK(host), remoteOK(name),
                  (o["file"] as? String).map({ $0.isEmpty || remoteOK($0) }) ?? true,
                  let one = try? JSONSerialization.data(withJSONObject: [o]),
                  let r = AgentIsland.parseHistory(one, dir: "@" + host).first, seen.insert(r.id).inserted else { return nil }
            let stale = (o["stale"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            return RemoteRecord(record: r, stale: stale)
        }.sorted { $0.host != $1.host ? $0.host < $1.host : $0.record.lastSeen > $1.record.lastSeen }
    }

    /// The transcript model's input for a live session.
    static func source(_ s: AgentSession) -> AgentTranscriptSource {
        let state = switch s.state {
        case .blocked: "blocked"
        case .working: "working"
        case .done: "done"
        case .idle: "idle"
        }
        return AgentTranscriptSource(key: s.key, dchVersion: s.version, dchState: state,
                                     sessionId: s.claudeSessionID, transcriptPath: s.transcriptPath,
                                     codex: AgentIsland.runsCodex(s, records: []))   // #2002: dch's `agent`, no record read
    }
}

/// #831 B1 step 2 (4.1a, rider R899-3): the lastLive map's home. The window's owner (`AgentsWindow`) keeps one for the
/// process and hands it to every model it builds, so a pane's last live sight outlives a window close; a model built
/// without one (tests) gets its own. B1 step 3 (R1193-3): pruned to the store's panes on load and on a layout delete.
@MainActor
final class AgentLastLiveHome {
    var map: AgentPaneLayout.LastLiveMap = [:]
}

/// #831 B1 step 2 (4.4, 11.2): one pane's runtime in the active layout: its own transcript model and its kept display
/// row. `ended` and `content` publish themselves (written only on a change), so a view of an UNFOCUSED pane is told of
/// an entry into or an exit from Ended, which changes no `selection` (step 1 review (a)).
@MainActor
final class AgentPaneRuntime: ObservableObject {
    let pane: UUID
    let transcript = AgentTranscriptModel()
    /// 4.4 M1: the session ended while this pane's transcript ran: its last live row, the blocks kept (suspended).
    @Published fileprivate(set) var ended: (target: PaneTarget, row: AgentSidebar.Row)?
    /// The pane's content as of the last resolve.
    @Published fileprivate(set) var content: PaneContent?
    /// The pane's live row as of the last resolve: what `ended` keeps when the session goes.
    fileprivate var liveRow: AgentSidebar.Row?
    /// #1477 (spec 15 C): this pane's own terminal, split gate on only; made by the model on first need (`paneTerminal`).
    fileprivate(set) var terminal: AgentTerminalController?

    init(pane: UUID) { self.pane = pane }
}

/// The window's state: the sidebar, the selection and one transcript model per pane of the active layout.
/// Energy (design "Energy"): nothing runs unless the window is open and visible.
/// While hidden the transcript is stopped and the age clock is off; `close` drops
/// the store subscription too.
@MainActor
final class AgentWindowModel: ObservableObject, AgentRemoteSessionsReader {
    @Published private(set) var sections: [AgentSidebar.Section] = [] { didSet { drawnMemo = nil } }
    /// #2061: each group's colour by id, the store's (set on a list change); published only when it changes.
    @Published private(set) var groupColors: [String: String] = [:]
    /// #831 B1 (spec 3.5): the focused pane's RESOLVED content as a row (`.live` -> .live(k), `.history` -> .history(id),
    /// anything else nil), written only by `settle()`. Stored so `$selection` publishes one change per change.
    @Published private(set) var selection: AgentSidebar.RowID?
    /// #831: the window's active layout. B1 step 3 (8.1): restored from the store on open (init, `layouts`), else a
    /// fresh one; every change is saved (`autosave`). Every selection change goes into its focused pane through the
    /// browse rule (`show`, 7.1). 15.0: a multi-pane layout keeps its whole tree here with the split gate off;
    /// `shownPanes` reduces it to the focused pane, and nothing saves that reduction.
    private(set) var layout = PaneLayout.single() {
        // #900 B2 step 5b (R900-5a-1): any writer but the drag's own move (perform, select, bind, the store refresh, a
        // pick, a nudge) ends a drag first: its live ratio is saved once, then this change by the didSet's rule.
        willSet { if dividerDrag != nil, !dragMoving { dragEnded() } }
        didSet {
            dragHints.verdicts.removeAll()   // #2282: a layout edit mid-drag never serves a stale verdict
            // #2526: the pane the focus left, while it showed something: an empty pane focused now (Split, its card) takes
            // a new session's folder from it (newSessionFocused).
            if layout.focused != oldValue.focused, oldValue.panes.contains(where: { $0.id == oldValue.focused && $0.target != nil }) {
                folderPane = oldValue.focused
            }
            // #2848: a browser pane takes the focus: a focus still pending on the terminal it left never lands.
            if layout.focused != oldValue.focused, webOwner(layout.focused) != nil { runtimes[oldValue.focused]?.terminal?.dropPendingFocus() }
            // #2849: a page gives the keyboard back when its pane loses the focus, or shows something else.
            if layout.focused != oldValue.focused || webOwner(layout.focused) == nil { webKeys?.drop() }
            // #1645: the old focused pane's terminal view outlives a focus switch now (AgentPaneTerminalColumn), so it no
            // longer drops the keys by leaving the window: it gives them up here, before adopt's focusSelection asks the
            // new pane's (pending until that one is live). Read before syncRuntimes can drop a closed pane's runtime.
            if AgentPaneLayout.splitsEnabled, layout.focused != oldValue.focused,
               let v = runtimes[oldValue.focused]?.terminal?.view, let w = v.window, w.firstResponder === v {
                w.makeFirstResponder(nil)
            }
            // 4.1a: a retarget or a closed pane loses its sight; a layout switch (another id) keeps every layout's.
            if oldValue.id == layout.id { lastLive = AgentPaneLayout.retargeted(lastLive, from: oldValue, to: layout) }
            syncRuntimes(switched: oldValue.id != layout.id)
            // #900 B2 step 4b (7.2): a new value settle() did not already tell (a zoom, a split, a close or focus move that
            // keeps the row) is published once, so the sidebar's "in view" glyphs redraw. Gate on only: nothing changes off.
            if !settle(), layout != oldValue, AgentPaneLayout.splitsEnabled { objectWillChange.send() }
            syncTier()   // R900-4b-1: a split or close moves the line too, so the stored tier never goes stale
            if dividerDrag == nil { autosave() }   // #900 B2 step 5a (8.1): a divider drag saves once, at its end
            // R1895 f1: a Swap Session… request no switcher took is dropped once the focus moves (a one-shot, never stale)
            if swapRequest != nil, layout.focused != oldValue.focused { swapRequest = nil }
            // R901-s4b-q2: another active layout ends an open inline rename (nothing written).
            if layoutRenaming != nil, layout.id != oldValue.id { layoutRenaming = nil }
        }
    }
    /// 8.1 / 8.2: where the layouts load from and save to: the owner passes the app's defaults, tests a private
    /// XCTestDefaults suite. nil: the model neither loads nor saves (every model built without one).
    private let layoutDefaults: UserDefaults?
    /// 8.1: the window's layouts as loaded and as last saved; nil without `layoutDefaults`.
    private(set) var layouts: PaneLayoutStore?
    /// Counts blob writes (tests: a change writes once, a publish that changes nothing writes nothing).
    private(set) var layoutWrites = 0
    /// #2848: a session's browser pane is in no saved layout any more: closed, its layout deleted, or something else put in
    /// it. Once for each session, from `autosave` alone; the parked layout is a saved one. Never for a switch, a zoom, the
    /// island off or a window that closes: the saved layouts keep the pane then. It runs in the middle of the change that
    /// took the pane, so it must not change the layout; closeWebPane does nothing from here (the pane is gone already).
    var webPaneGone: ((AgentSessionKey) -> Void)?
    /// #1538: the active layout set aside while the single-pane view shows a session outside a made layout; nil otherwise.
    /// The single-pane view is not a layout: never stored, never counted against the 9, no Layouts row is active.
    private(set) var parked: PaneLayout?
    /// #1538, #1895 (operator 2026-11-23: no edit mode): a layout the person made: the split gate on, a store loaded and the
    /// Layouts section's show rule (two panes or more, or two layouts or more; the lone one-pane layout follows the pick).
    /// Then a sidebar pick of a session outside it opens the single-pane view (lockedShowing) unless the focused pane is
    /// empty (it takes the pick); every change of it is saved at once (autosave); the single-pane view never is.
    var layoutMade: Bool {
        guard AgentPaneLayout.splitsEnabled, let s = layouts else { return false }
        return parked != nil || layout.panes.count >= 2 || s.layouts.count >= 2 || Self.keepsPages(layout)
    }

    /// #2791: a browser pane alone in its layout. The only layout too is then set aside by a pick (layoutMade), so its pages
    /// go on, and the Layouts section shows, the way back to it. #2792: so with a hidden one.
    private static func keepsPages(_ l: PaneLayout) -> Bool { !l.hidden.isEmpty || l.panes.count == 1 && l.panes.first?.target?.webOwner != nil }

    /// #901 B3 step 2 (decision c): the pane bind(nil) emptied in memory and the target it had; nil while the island is on.
    private var offEmptied: (layout: UUID, pane: UUID, target: PaneTarget?)?
    /// R899-2: the browse rule's refusal of the last pick (select() kept the layout as it was); the next pick that
    /// lands drops it. The pane notice line (3.3) draws its `notice`.
    @Published private(set) var paneRefusal: PaneRefusal?
    /// #831 A2 (4.1a): the panes' last live sights, stamped by `stampLastLive` in the store's publish sink only.
    /// B1 step 2 (R899-3): kept by the window's owner (`lastLiveHome`), so it outlives this model.
    private(set) var lastLive: AgentPaneLayout.LastLiveMap {
        get { lastLiveHome.map }
        set { lastLiveHome.map = newValue }
    }
    let lastLiveHome: AgentLastLiveHome
    /// False while the island is off (no store): the window says so.
    @Published private(set) var hasStore = false { didSet { sidebarColumnMoved() } }
    /// #831 B1 step 2 (11.2): one runtime per pane of the active layout, keyed by pane id; freed by a close.
    private(set) var runtimes: [UUID: AgentPaneRuntime] = [:]
    var focusedRuntime: AgentPaneRuntime? { runtimes[layout.focused] }
    /// After `close()` (no runtime left): a model that never starts, for a late reader.
    private lazy var detachedTranscript = AgentTranscriptModel()
    /// The focused pane's conversation model (every existing reader, the view included, means that pane's). The same
    /// object across a row change in that pane (rewrite 11, restated per pane runtime); another pane's is another.
    var transcript: AgentTranscriptModel { focusedRuntime?.transcript ?? detachedTranscript }
    /// The shown panes (11.1) from frames in `paneArea`: with the split gate off, the focused pane alone (15.0).
    /// #900 B2 step 2 (7.4): zoomed, the zoomed pane (always the focused one) alone; the frames stay the tiling.
    var shownPanes: Set<UUID> { panesShown(in: paneArea) }
    /// `shownPanes` for `area` (#2124: paneArea's old value, to tell a resize that changes them).
    func panesShown(in area: CGRect) -> Set<UUID> {
        let tiled = Set(paneFrames(in: area).keys)
        guard AgentPaneLayout.splitsEnabled, let z = layout.zoomed, tiled.contains(z) else { return tiled }
        return [z]
    }
    /// #900 B2 step 4b (7.2): the rows of the sessions shown in the active layout other than the focused pane's (the
    /// sidebar's "in view" glyph). From `shownPanes`, so a zoom or the too-small fallback (the focused pane alone) gives
    /// none. O(panes): one tiling walk and one resolved row per pane. Empty with the split gate off; the sidebar reads
    /// it once per section. `paneArea` is not published; a resize across the too-small line is (`paneTooSmall`).
    var inViewRows: Set<AgentSidebar.RowID> {
        guard AgentPaneLayout.splitsEnabled else { return [] }
        let shown = shownPanes
        var rows = Set(layout.panes.compactMap { p in
            shown.contains(p.id) && p.id != layout.focused ? Self.resolvedRow(runtimes[p.id]?.content) : nil
        })
        if let selection { rows.remove(selection) }   // the focused pane's session keeps the selection bar alone
        return rows
    }
    /// 3.3 (#900 B2 step 2): the minimum pane, 300x200·s: the one value paneFrames tiles with and perform's split
    /// checks, so a split that passes its room check is always drawn tiled.
    var paneMinimum: CGSize { CGSize(width: sz(PaneLayout.minimumPane.width), height: sz(PaneLayout.minimumPane.height)) }
    /// #831 B1 step 4: the panes to draw in `area` and where (the view passes its own size, so a frame is never a
    /// layout pass behind): the layout's frames; too small (3.4): the focused pane alone at the whole area.
    func paneFrames(in area: CGRect) -> [UUID: CGRect] {
        switch layout.frames(in: area, minimum: paneMinimum, splitsEnabled: AgentPaneLayout.splitsEnabled) {
        case let .tiled(f): f
        case let .tooSmall(id): [id: area]
        }
    }
    /// The pane area's size: written by the view (AgentPaneArea, R1193-4) and by tests. `.zero`: the focused pane alone.
    /// Not @Published (the view draws from its own size); the same size again follows nothing.
    var paneArea: CGRect = .zero {
        didSet {
            guard paneArea != oldValue else { return }
            dragHints.verdicts.removeAll()   // #2282: the split's room is an input of the verdict
            paneAreaChanges += 1
            // #2124: follow() reads the area only through shownPanes: a resize that shows the same panes (the docked
            // X-ray drawer's room on a split window) follows nothing; the first measure and a too-small crossing do
            if oldValue.isEmpty || panesShown(in: oldValue) != shownPanes { paneAreaFollows += 1; follow() }
            syncTier(); syncRowFlags()
        }
    }
    /// #2124: the paneArea changes that ran follow() (tests: a docked drawer's open or close runs none).
    private(set) var paneAreaFollows = 0
    /// #2094: the sidebar rows' selected and in-view flags (AgentSidebarRowFlags), a mirror of `selection` and
    /// `inViewRows` synced where they change: settle() (every selection write, every layout change, every store refresh)
    /// and paneArea (the too-small fallback). The model stays the source of truth.
    let rowFlags = AgentSidebarRowFlags()
    private func syncRowFlags() { rowFlags.sync(selection: selection, inView: inViewRows) }
    /// #2131: the sidebar list's items whose whole frame is inside its visible area (AgentSidebarList's
    /// onScrollTargetVisibilityChange, threshold 1); not published: only the scroll to the selection reads it.
    var sidebarFullyVisible: Set<AgentSidebarList.ItemID> = []
    /// #900 B2 step 6b2e (R900-4b-1, 3.4): the too-small tier of `paneArea` for the active layout, published so a resize
    /// that only crosses the line redraws what reads the shown panes (glyphs, menus). Gate on only; written only on a
    /// change, from paneArea's didSet (the view's onAppear/onChange actions, after the body pass) and the layout's.
    @Published private(set) var paneTooSmall = false
    private func syncTier() {
        guard AgentPaneLayout.splitsEnabled else { return }   // gate off: nothing read, nothing written
        // #1697: an unmeasured area (.zero, before the view's first pass) is not too small. #3351: nothing the tier shows
        // takes height from the area, so the line is the same both ways.
        let t = if paneArea.isEmpty { false } else if case .tooSmall = layout.frames(in: paneArea, minimum: paneMinimum, splitsEnabled: true) { true } else { false }
        if t != paneTooSmall { paneTooSmall = t }
    }
    /// Counts `paneArea` changes (tests: the same size twice is one change).
    private(set) var paneAreaChanges = 0
    /// 4.2 "Pick Another": the window gives the sidebar the keys (AgentsWindow wires it; tests count it).
    var focusSidebar: () -> Void = {}
    /// #1925: the sidebar column came, went or changed mode: the window re-reads its minimum (AgentsWindow wires it).
    var sidebarColumnChanged: () -> Void = {}
    /// #1925: the column's mode, shown state or store changed. R1923 i1: the drag handle may have left the tree mid-drag
    /// (its gesture is cancelled, no mouse-up comes), so a live sidebar drag ends here, as dragBegan ends a divider's.
    private func sidebarColumnMoved() {
        sidebarDragEnded()
        sidebarColumnChanged()
    }

    /// #831 7.2 (R6.1): which side takes plain arrows and Return; replaces the window's own Bool (`sidebarFocused` now
    /// reads and writes this). Set by a click (`mouseDown`), Tab, Pick Another and the pane focus actions; a publish, an
    /// autosave or an attention change never sets it (R6.9). Not @Published: nothing draws it.
    var keyFocus: PaneKeys.KeyFocus = .sidebar
    /// #2849: the window's hand on the keyboard of the pages; nil: no window.
    weak var webKeys: AgentWebKeys?

    /// #900 B2 step 4 (7.2, R900-2): the sidebar hidden by ⌃⌘S; read from `Preferences.agentWindowSidebarHidden` (a
    /// Bool, nothing else) when the model is made and written on every toggle. Drawn only through `sidebarShown`.
    @Published private(set) var sidebarHidden = EngineSettings.current.agentWindowSidebarHidden { didSet { sidebarColumnMoved() } }
    /// The sidebar is drawn: always with the split gate off (15.0: the parent's window), else unless hidden. The root
    /// view, `sidebarFrame` and `paneAreaFrame` all read this one value.
    /// #1379: Slide draws no column; its sidebar is shown only while it is slid in (an overlay over the panes).
    var sidebarShown: Bool {
        sidebarMode == .slide ? slideOpen : !(AgentPaneLayout.splitsEnabled && sidebarHidden)
    }

    /// #1379: Settings' and the Go menu's sidebar mode (Preferences.agentSidebarMode), read when the model is made.
    @Published private(set) var sidebarMode = EngineSettings.current.agentSidebarMode { didSet { sidebarColumnMoved() } }
    /// #1379 Slide: slid in by the pointer at the window's left edge (#1458: its hover area; out again a while after it
    /// leaves the area and the sidebar), or pinned by Control-Command-S.
    @Published private(set) var slideRevealed = false
    @Published private(set) var slidePinned = false
    var slideOpen: Bool { slideRevealed || slidePinned }
    /// #1379: Reduce Motion, read on every slide (tests set it); on, the sidebar shows and hides at once.
    static var reduceMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// #1379 tests: the last slide's animation was on (nil: no slide yet).
    private(set) var lastSlideAnimated: Bool?

    /// #1379: the full sidebar's width and Mini's rail. #1470 a2 (operator 2026-11-17, "Widen the sidebar"): TIP's sz(290)
    /// plus how much wider the full row's chip column (all 18 chips) is than the nine Command chips' (Mini's column), so a
    /// row's title and badges keep TIP's room; the panes are that much narrower.
    static var fullSidebarWidth: CGFloat { fullSidebarWidth(at: ThemeRuntime.scale) }
    static func fullSidebarWidth(at scale: CGFloat) -> CGFloat { 290 * scale + digitColumnExtra(at: scale) }
    /// #1470 a2: that difference at the current UI scale, from the chip views' exact ideal widths (once per scale).
    static var digitColumnExtra: CGFloat { digitColumnExtra(at: ThemeRuntime.scale) }
    static func digitColumnExtra(at scale: CGFloat) -> CGFloat {
        if let w = digitColumnExtraByScale[scale] { return w }
        let saved = ThemeRuntime.scale
        ThemeRuntime.scale = scale   // the chips' fonts and paddings read it while they are measured
        defer { ThemeRuntime.scale = saved }
        let w = AgentSidebarRowView.idealWidths(AgentSidebarRowView.digitColumn, AgentSidebarRowView.miniDigitColumn)
        guard w.count == 2 else { return 0 }   // not measured: TIP's width, and measured again on the next read
        digitColumnExtraByScale[scale] = max(0, w[0] - w[1])
        return max(0, w[0] - w[1])
    }
    private static var digitColumnExtraByScale: [CGFloat: CGFloat] = [:]
    /// #1457: Mini's rail fits a name of `miniNameLength` wide characters, its superscript, the mark and needs-you slots
    /// (AgentSidebarRowView.miniWidestLine, measured at the current UI scale, once per scale), and the list's padding.
    static var miniSidebarWidth: CGFloat { miniSidebarWidth(at: ThemeRuntime.scale) }
    static func miniSidebarWidth(at scale: CGFloat) -> CGFloat {
        if let w = miniSidebarWidthByScale[scale] { return w }
        let saved = ThemeRuntime.scale
        ThemeRuntime.scale = scale   // the line's fonts and paddings read it while it is measured
        defer { ThemeRuntime.scale = saved }
        // not measured: the full sidebar (nothing clips), measured again on the next read
        guard let line = AgentSidebarRowView.idealWidths(AgentSidebarRowView.miniWidestLine, EmptyView()).first, line > 0 else {
            return fullSidebarWidth
        }
        let w = (line + 2 * sz(8)).rounded(.up)   // AgentSidebarView's list pads each side by sz(8)
        miniSidebarWidthByScale[scale] = w
        return w
    }
    private static var miniSidebarWidthByScale: [CGFloat: CGFloat] = [:]
    /// #1457: Mini's quick full-name tooltip (its rows report their hover to it).
    let miniTip = AgentMiniTip()
    /// #1923: Full's (and Slide's overlay's) dragged width; fullSidebarWidth stays its minimum.
    let sidebarWidth = AgentSidebarWidth()
    /// #2459: the X-ray drawer's header drag (its drop zones); the sidebar zone only while the Full sidebar shows.
    // #2472 (QA q1340): weak, a hint-layer pass or a gesture's end during the window's close reads false, never traps
    lazy var xrayDrag = XrayDockDrag { [weak self] in self.map { $0.sidebarShown && $0.sidebarMode == .full } ?? false }
    /// R1923 i1: the live drag's gesture start (nil between drags and for the keyboard's steps).
    private var sidebarDragOrigin: CGFloat?
    /// #1923: a drag on the Full sidebar's line moved `dx` since it began: the terminals re-grid at its end only (as 7.5's
    /// divider drag), so a tick is the layout alone. R1923 i1: `from` is the gesture's start (nil: the keyboard's step);
    /// a new start while a drag is live is a new drag whose last one never ended: that one ends first, and this restarts
    /// from the drawn width.
    func sidebarDragged(by dx: CGFloat, from x: CGFloat? = nil) {
        if let x, x != sidebarDragOrigin { sidebarDragEnded(); sidebarDragOrigin = x }
        if !sidebarWidth.dragging { for t in allTerminals { t.liveResizeStarted() } }
        sidebarWidth.dragged(by: dx)
    }
    /// #1923: the drag's mouse-up: the width is written once and each terminal pushes its grid once.
    func sidebarDragEnded() {
        sidebarDragOrigin = nil
        guard sidebarWidth.dragging else { return }
        sidebarWidth.ended()
        for t in allTerminals { t.liveResizeEnded() }
    }
    /// #1379: the width the sidebar column takes from the panes: Full, Mini's rail, Slide none (its sidebar is an overlay).
    var sidebarColumnWidth: CGFloat {
        switch sidebarMode {
        case .full: return sidebarWidth.drawn
        case .mini: return Self.miniSidebarWidth
        case .slide: return 0
        }
    }

    /// #1379: a new mode from Settings or the Go menu, saved and drawn at once; Slide starts slid out.
    func setSidebarMode(_ m: AgentSidebarMode) {
        Preferences.agentSidebarMode = m
        guard m != sidebarMode else { return }
        sidebarMode = m
        (slideRevealed, slidePinned, slideInArea, slideInSidebar, slideAreaHeld) = (false, false, false, false, false)
        slideCancel()
        if m == .mini, historyFilterOpen || !historyQuery.isEmpty { cancelHistoryFilter() }   // #2424: the rail draws no History header
        if !sidebarShown { keyFocus = .pane }
    }

    /// #1379 Slide: the sidebar's enter (true) reveals at once, its exit (false) hides `slideHideDelay` later unless the
    /// pointer is back over the sidebar or the hover area by then (#1458); a pinned sidebar stays. Other modes: nothing.
    /// #1461: while a menu or popover of the sidebar is open an exit is held (it stays revealed and keeps the keys); an
    /// enter drops the held exit.
    func slide(_ reveal: Bool) {
        guard sidebarMode == .slide else { return }
        slideInSidebar = reveal
        slideExitHeld = slideMenusOpen > 0 && !reveal
        if reveal {
            slideCancel()
            if !slideRevealed { animateSlide { slideRevealed = true } }
        } else {
            slideHideLater()
        }
    }

    /// #1458: the hover area's dwell before it opens the sidebar, and the wait after the pointer has left both the area
    /// and the sidebar before it hides. Static seams: tests shorten them.
    static var slideOpenDelay: Duration = .milliseconds(150)
    static var slideHideDelay: Duration = .milliseconds(1500)
    /// #1458: the pointer is over the hover area or the slid sidebar (their trackers' enter, move and exit).
    private(set) var slideInArea = false
    private(set) var slideInSidebar = false
    /// #1458: Control-Command-S closed the sidebar with the pointer in the area: no dwell starts from it until the area
    /// reports the pointer left (a move there would else reopen it 150 ms later).
    private(set) var slideAreaHeld = false
    /// #1458: the pending dwell (open) or hide.
    private var slideTimer: (open: Bool, task: Task<Void, Never>)?

    /// #1458: the hover area's enter or move (true) and exit (false). Slid out: inside starts the dwell (a move keeps a
    /// running one), outside drops it, so a pass that leaves sooner opens nothing. Slid in: inside drops a pending hide,
    /// outside starts it unless the pointer is over the sidebar. A move also reopens after a hide that landed (or an
    /// area made) with the pointer already inside, which sends no fresh enter.
    func slideArea(_ inside: Bool) {
        guard sidebarMode == .slide else { return }
        slideInArea = inside
        if !inside { slideAreaHeld = false }
        guard !slideAreaHeld else { return }
        switch (slideRevealed, inside) {
        case (false, true): slideLater(open: true)
        case (false, false), (true, true): slideCancel()
        case (true, false): slideHideLater()
        }
    }

    /// #1458: starts the hide unless the pointer is over the area or the sidebar, or a sidebar menu holds the exit.
    private func slideHideLater() {
        guard slideRevealed, !slideInArea, !slideInSidebar, !slideExitHeld else { return }
        slideLater(open: false)
    }

    private func slideLater(open: Bool) {
        guard slideTimer?.open != open else { return }   // a running dwell or hide keeps its start
        slideTimer?.task.cancel()
        let delay = open ? Self.slideOpenDelay : Self.slideHideDelay
        slideTimer = (open, Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.slideTimer = nil
            self.slideTimerFired(open)
        })
    }

    private func slideCancel() {
        slideTimer?.task.cancel()
        slideTimer = nil
    }

    /// The states are checked again when the wait lands: the pointer may have come back, or a menu opened meanwhile.
    private func slideTimerFired(_ open: Bool) {
        guard sidebarMode == .slide else { return }
        if open {
            guard slideInArea, !slideAreaHeld, !slideRevealed else { return }
            slideInSidebar = true   // the area lies inside the sidebar's width; its tracker assumes inside (no enter comes)
            animateSlide { slideRevealed = true }
        } else {
            guard slideRevealed, !slideInArea, !slideInSidebar else { return }
            if slideMenusOpen > 0 { slideExitHeld = true; return }   // #1461: the menu's last close runs it
            animateSlide { slideRevealed = false }
        }
    }

    /// #1461: menus, submenus and popovers the slid sidebar has open now, and an exit that came while one was.
    private(set) var slideMenusOpen = 0
    private(set) var slideExitHeld = false

    /// #1461: a sidebar menu or popover opened (true) or closed (false). The last close runs a held exit (the pointer
    /// left and did not come back), the normal exit path (#1458: the hide follows after its delay).
    func slideMenu(_ open: Bool) {
        slideMenusOpen = max(0, slideMenusOpen + (open ? 1 : -1))
        guard slideMenusOpen == 0, slideExitHeld else { return }
        slideExitHeld = false
        slide(false)
    }

    private func animateSlide(_ change: () -> Void) {
        let still = Self.reduceMotion()
        lastSlideAnimated = !still
        withAnimation(still ? nil : .easeOut(duration: 0.15), change)
        if !slideOpen { keyFocus = .pane }
    }

    /// ⌃⌘S (through `perform`) and the band's show-sidebar glyph: hides or shows the sidebar and saves the choice.
    /// Hidden, the panes take the keys (a hidden sidebar never holds them); shown again, the keys stay where they are.
    /// #1379 Slide: pins the slid-in sidebar open or closed instead (nothing saved; any split gate).
    func toggleSidebar() {
        if sidebarMode == .slide {
            slideAreaHeld = slideOpen && slideInArea   // a chord close holds the area; the opening chord drops it
            slideCancel()   // a dwell already running must not land after the chord
            animateSlide { slidePinned = !slideOpen; slideRevealed = false }
            return
        }
        sidebarHidden.toggle()
        Preferences.agentWindowSidebarHidden = sidebarHidden
        if sidebarHidden { keyFocus = .pane }
    }

    /// 4.2 "Pick Another": focuses the pane and gives the sidebar the keys; starts nothing.
    func pickAnother(_ pane: UUID) {
        keyFocus = .sidebar   // before adopt: the sidebar keeps the keys (adopt's rule asks the pane's input only for .pane)
        if pane != layout.focused, case let .success(l) = layout.focus(pane) { adopt(l) }
        if !sidebarShown { toggleSidebar() }   // #900 B2 step 4: the pick is made in the sidebar, so it shows again
        focusSidebar()
    }

    /// 4.2 "Close Pane": the last pane is refused (7.3), so a one-pane window draws no Close Pane. 7.2: a close moves the
    /// keys to the panes.
    /// #1817 (operator 2026-11-21): a close is saved; the single-pane view's one
    /// pane never closes (close refuses the last pane).
    func closePane(_ pane: UUID) {
        let sp = Perf.begin("agents.paneClose")   // #2077
        defer { Perf.end("agents.paneClose", sp) }
        let shown = layout.focused
        if case let .success(l) = layout.close(pane) {
            keyFocus = .pane; adopt(l); autosave(); cancelFormOfClosed(pane, shown: shown); closedToOne()
        }
    }

    /// #1894 (operator 2026-11-23): a close that leaves one pane deletes the layout: the session left is shown on its own (the pick rule over the layout deleteLayout handed over to:
    /// a pane of it that shows the session is focused, else the single-pane view; unlocked, the one pane takes it). The
    /// lone layout is never deleted (.lastLayout): it stays as the one-pane layout, the Layouts section hidden as before.
    private func closedToOne() {
        guard AgentPaneLayout.splitsEnabled, parked == nil, layout.panes.count == 1 else { return }
        let left = layout.panes.first?.target
        if Self.keepsPages(layout) { return }   // #2848: a browser pane left alone keeps its layout, and so its pages
        guard deleteLayout(layout.id) == nil, let id = Self.rowID(left) else { return }
        if case let .success(l) = layoutMade ? lockedShowing(id) : showing(id), l != layout { adopt(l); autosave() }   // #1895 (R1894 i2): saved at once
    }

    /// #1659: the one rule for every close (⌘W, Close Pane, the pills, a VoiceOver press): the form is drawn in the focused
    /// pane (`shown`, read BEFORE the action), so when that pane closes the form goes with it (Cancel's path, nothing
    /// starts). Another pane's close leaves it.
    private func cancelFormOfClosed(_ pane: UUID, shown: UUID) {
        if newSession != nil, pane == shown { cancelNewSession() }
    }

    /// #900 B2 step 1 (12.1, 7.3, 7.4): a tree key's action on the active layout; the window calls it only for
    /// `PaneKeys.treeAction` (the split gate on). True: it acted, so the window swallows the chord: the layout changed,
    /// or a refused split put its refusal in the pane notice line (R899-2's `paneRefusal`). False (an edge with no
    /// neighbour, an action this step does not route, the window closed): the chord goes on as before #831.
    /// Zoom: frames ignore it (the view still draws the tiling until step 3); shownPanes and follow() honour it (step
    /// 2), so a focus key while zoomed moves the zoom: one pane suspends, one starts (7.4).
    @discardableResult
    func perform(_ a: PaneAction, pane: UUID? = nil) -> Bool {
        guard !closed else { return false }
        // #2077: split and close pane only (the focus moves are not timed)
        let spName: StaticString = a == .closePane ? "agents.paneClose" : "agents.paneOpen"
        var sp = a == .closePane || a == .split(.columns) || a == .split(.rows) ? Perf.begin(spName) : nil
        defer { Perf.end(spName, &sp) }
        // #900 B2 step 6b1 (R900-6a-1): `pane` (a header "⋯" item's) is focused in the result, so a choice writes once.
        let shown = layout.focused
        let base = pane.flatMap { try? layout.focus($0).get() } ?? layout
        let next: Result<PaneLayout, PaneRefusal>
        var closing: UUID?
        switch a {
        case let .split(axis):
            next = splitting(axis, pane: pane)
            // #1700: the single-pane view's split makes a new layout of it (as "+" then a split)
            if parked != nil, case let .success(l) = next { keyFocus = .pane; unpark(l); return true }
        case .closePane:
            // #1817: saved below. #1700: the single-pane view swallows it with no notice (never the window close)
            if parked != nil { return true }
            closing = base.focused
            next = base.close(base.focused)
        case let .focus(d):
            // The tree's tiling in a fixed square: adjacency depends on the ratios only, never on the size or the minimum.
            let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            guard case let .tiled(f) = base.frames(in: square, minimum: .zero, splitsEnabled: true),
                  let id = base.neighbour(of: base.focused, direction: d, frames: f) else { return false }
            next = base.focus(id)
        case let .cycle(step):
            next = base.focus(step < 0 ? base.previous : base.next)
        case .zoom:
            next = .success(base.toggleZoom())
        case .toggleSidebar:   // #900 B2 step 4: always acts, so ⌃⌘S is always swallowed (gate on)
            toggleSidebar()
            return true
        default:
            return false
        }
        switch next {
        case let .success(l):
            guard l != layout else { return false }
            if paneRefusal != nil { paneRefusal = nil }
            keyFocus = .pane   // 7.2: every pane focus action, split and close
            // #1895: a split focuses its new empty pane, which takes the next sidebar pick (select's empty-pane rule).
            adopt(l)
            if closing != nil { autosave() }   // #1817: a close is saved
            closing.map { cancelFormOfClosed($0, shown: shown) }
            if closing != nil { closedToOne() }   // #1894
            return true
        case let .failure(r):
            if base != layout { keyFocus = .pane; adopt(base) }   // the menu's pane is focused even when its action is refused
            guard case .split = a else { return false }
            paneRefusal = r
            return true
        }
    }

    /// #900 B2 step 6a: what Split answers for the focused pane, or for `pane` once focused (the header "⋯" of an
    /// unfocused pane focuses it first): perform's own call, so the menu and the key share one cap and one room rule.
    func splitting(_ axis: PaneNode.Axis, pane: UUID? = nil) -> Result<PaneLayout, PaneRefusal> {
        countDryRun()
        // #1826 (operator 2026-11-21): Split is saved (perform); #1700: the single-pane view splits (unpark).
        let l = pane.flatMap { try? layout.focus($0).get() } ?? layout
        // The same minimum paneFrames tiles with, so a split that passes here is drawn tiled.
        return l.split(axis: axis, minimum: paneMinimum, in: CGRect(origin: .zero, size: paneArea.size))
    }

    #if DEBUG
    /// Tests (R900-6b1-3): calls of `showing` and `splitting` (the menus' dry runs), read around one body pass.
    private(set) var dryRuns = 0
    #endif
    private func countDryRun() {
        #if DEBUG
        dryRuns += 1
        #endif
    }

    /// 7.6: the first click on an unfocused pane focuses it; the panes take the keys (7.2).
    /// #1895: Swap Session… chosen for this pane: its title switcher opens its list and clears it (AgentPaneSwitcherButton).
    /// R1895 f1: a focus move drops it (layout's didSet); swapMenu offers none for a pane that draws no switcher.
    @Published var swapRequest: UUID?

    func focusPane(_ pane: UUID) {
        keyFocus = .pane
        if pane != layout.focused, case let .success(l) = layout.focus(pane) { adopt(l) }
    }

    /// 7.2: the sidebar's frame in the root view's content of `size` (top-left origin; AgentWindowRootView.split: the
    /// sidebar sidebarWidth.drawn wide (#1923), a 1 pt line, the pane area). nil while no sidebar is drawn (the island off: one message;
    /// #900 B2 step 4: hidden by ⌃⌘S, so a click where it was is the pane area's).
    func sidebarFrame(in size: CGSize) -> CGRect? {
        hasStore && sidebarShown ? CGRect(x: 0, y: 0, width: sidebarMode == .mini ? Self.miniSidebarWidth : sidebarWidth.drawn,
                                           height: size.height) : nil   // #1379: Slide's overlay is the full width
    }

    /// The pane area's frame in the same content: right of the sidebar and its line, under the band while it is shown
    /// (AgentWindowBand.shown; 9.1: a click on the band is in no pane), else the whole height; nil with no store.
    func paneAreaFrame(in size: CGSize) -> CGRect? {
        let band = AgentWindowBand.shows(self) ? AgentWindowBand.height : 0   // #1538: the view's own rule
        // #900 B2 step 4: hidden, the pane area starts at x = 0; #1379: so does it under Slide's overlay (never shrunk)
        let lead = sidebarShown && sidebarMode != .slide ? sidebarColumnWidth + 1 : 0
        // #2458: less the docked drawer's room in several panes (AgentPaneArea's own frame), so a click in it is in no pane
        return hasStore ? xrayRoom.inset(CGRect(x: lead, y: band, width: max(0, size.width - lead),
                                                height: max(0, size.height - band))) : nil
    }

    /// #2458: the room the window's one X-ray drawer takes in the pane area (several panes, docked; AgentPaneArea writes it
    /// on a change). Not published: only the click and divider rules read it.
    var xrayRoom = XrayRoom()

    /// 7.2 / 7.6: a left mouse-down at `p` in the content of `size` (top-left origin). Outside data: a point or size that
    /// is not finite changes nothing. In the sidebar: the sidebar takes the keys. In a pane frame: the panes do, and an
    /// unfocused pane is focused (`AgentsNSWindow.firstClick`). Elsewhere (the 1 pt line, the band): nothing changes.
    /// True: the click only focused a pane, so the window swallows it with its drags and its up. #1707: a down in the
    /// unfocused pane's header focuses it and passes (false), so the header control under it acts on that click.
    /// #900 B2 step 4b (7.4, N900-f): zoomed, the view draws the zoomed pane over the whole pane area and no other
    /// (AgentPaneArea.drawn), so a down anywhere in the area is that pane's: the panes take the keys and the click
    /// passes (never a hidden pane's tile). Checked after the finiteness guard, so it never reads a non-finite frame.
    func mouseDown(at p: CGPoint, in size: CGSize) -> Bool {
        guard p.x.isFinite, p.y.isFinite, size.width.isFinite, size.height.isFinite else { return false }
        if sidebarFrame(in: size)?.contains(p) == true { keyFocus = .sidebar; return false }
        guard let a = paneAreaFrame(in: size), a.contains(p) else { return false }
        let local = CGPoint(x: p.x - a.minX, y: p.y - a.minY), area = CGRect(origin: .zero, size: a.size)
        let frames = paneFrames(in: area), drawn = AgentPaneArea.drawn(self, in: area)
        if drawn.count < frames.count, let z = drawn.keys.first {
            focusPane(z)   // the focused pane: the layout stays as it is
            return false
        }
        guard frames.values.contains(where: { $0.contains(local) }) else { return false }
        keyFocus = .pane
        guard let id = AgentsNSWindow.firstClick(at: local, frames: frames, focused: layout.focused) else { return false }
        focusPane(id)
        // #1707 (OQ-170 b): in the pane's header (X-ray, "...", the title chip) the same click acts too; the body only focuses.
        return !AgentsNSWindow.inHeader(local, frames[id])
    }

    // MARK: 7.5 Dividers (#900 B2 step 5a; split gate on only)

    /// A divider in a pane area: the split at `path` (0 = first, 1 = second, from the root), its axis, its 1 pt line (the
    /// second side's leading edge, where AgentPaneArea.edge draws it) and the split's own rect.
    struct Divider: Equatable {
        let path: [Int]
        let axis: PaneNode.Axis
        let line: CGRect
        let split: CGRect
        /// R900-5b-q1: the split's identity: the pane ids of its first and of its second side, in tree order.
        let sides: [[UUID]]
        /// The line widened to 6·s across its axis, centred on it, clipped to the split's rect. Frames abut, so it overlaps
        /// both neighbours' edges: inside it the divider wins over the panes (checked before the first-click rule).
        @MainActor var hitArea: CGRect {
            let d = (1 - sz(6)) / 2
            return line.insetBy(dx: axis == .columns ? d : 0, dy: axis == .rows ? d : 0).intersection(split)
        }
    }

    /// 7.5: the dividers in a pane area of `size`, parents before children. None with the gate off, one pane, zoomed,
    /// too small (3.4: the focused pane alone) or a size that is not finite (refused before any use).
    func dividers(in size: CGSize) -> [Divider] {
        // #1826: a divider drag, equalize and nudge are saved, like #1817's close
        guard AgentPaneLayout.splitsEnabled, size.width.isFinite, size.height.isFinite, layout.zoomed == nil
        else { return [] }
        let area = CGRect(origin: .zero, size: size)
        guard case let .tiled(f) = layout.frames(in: area, minimum: paneMinimum, splitsEnabled: true), f.count > 1 else { return [] }
        var out: [Divider] = []
        func walk(_ n: PaneNode, _ r: CGRect, _ path: [Int]) {
            guard case let .split(axis, ratio, a, b) = n else { return }
            let (x, y) = PaneNode.divide(r, axis, ratio)
            out.append(Divider(path: path, axis: axis, line: axis == .columns
                ? CGRect(x: y.minX, y: r.minY, width: 1, height: r.height) : CGRect(x: r.minX, y: y.minY, width: r.width, height: 1),
                               split: r, sides: [a.panes.map(\.id), b.panes.map(\.id)]))
            walk(a, x, path + [0])
            walk(b, y, path + [1])
        }
        walk(layout.tree, area, [])
        return out
    }

    /// 7.5: the divider whose hit area holds `p` (pane-area coordinates, outside data: not finite is nil first); a parent
    /// before its children, so where a nested line meets its parent's the parent's is hit.
    func divider(at p: CGPoint, in size: CGSize) -> Divider? {
        guard p.x.isFinite, p.y.isFinite else { return nil }
        return dividers(in: size).first { $0.hitArea.contains(p) }
    }

    /// The divider drag under way: the divider, where it began along its axis, the split's ratio then, the area's size.
    private(set) var dividerDrag: (divider: Divider, start: CGFloat, ratio: Double, size: CGSize)?
    /// True only while dragMoved adopts its own move (the one writer of `layout` that keeps the drag).
    private var dragMoving = false
    /// R900-5a-1: the left button's down began a divider drag: the window's route swallows that button's drags and its
    /// up even after the drag was ended by something else (a key, a close, resign key). Reset by the up and the next down.
    var dividerHeld = false

    /// 7.5: a left mouse-down at `p` in a pane area of `size`: on a divider it begins that divider's drag (true). A
    /// double-click (`clicks` 2 or more) first equalizes that split alone (deep false), saved once by the didSet.
    /// Anywhere else false, nothing changes. A drag whose up never came is ended first.
    func dragBegan(at p: CGPoint, in size: CGSize, clicks: Int = 1) -> Bool {
        if dividerDrag != nil { dragEnded() }
        guard !closed, let d = divider(at: p, in: size) else { return false }
        if clicks >= 2, case let .success(l) = layout.equalize(path: d.path, deep: false), l != layout { adopt(l); autosave() }
        guard case let .split(_, ratio, _, _)? = layout.tree.locate(d.path[...], in: .zero)?.node else { return false }
        dividerDrag = (d, d.axis == .columns ? p.x : p.y, ratio, size)
        for t in allTerminals { t.liveResizeStarted() }   // 7.5: each terminal re-grids at the drag's end only (one setSize)
        return true
    }

    /// 7.5: the drag at `p`: ratio = the ratio at the start + the move along the axis / the split's length (compared
    /// first: at least 1 pt, so never a division by zero; p and the start are finite, so the ratio is), through setRatio
    /// (clamped at the minimum, 3.3), adopted live and NOT saved. An equal ratio (held at the clamp) adopts nothing.
    func dragMoved(to p: CGPoint) {
        guard let g = dividerDrag, p.x.isFinite, p.y.isFinite else { return }
        let length = g.divider.axis == .columns ? g.divider.split.width : g.divider.split.height
        guard length >= 1 else { return }
        let r = g.ratio + Double(((g.divider.axis == .columns ? p.x : p.y) - g.start) / length)
        guard case let .success(l) = layout.setRatio(path: g.divider.path, r, minimum: paneMinimum,
                                                     in: CGRect(origin: .zero, size: g.size)), l != layout else { return }
        dragMoving = true
        defer { dragMoving = false }
        adopt(l)
    }

    /// 7.5 / 8.1: the drag ends (its mouse-up): saved once, and only when the layout differs from the saved one (a drag
    /// back to its start writes nothing); the terminal pushes its grid once.
    func dragEnded() {
        guard dividerDrag != nil else { return }
        dividerDrag = nil
        for t in allTerminals { t.liveResizeEnded() }
        autosave()   // #1826: a drag saves once, at its end
    }

    /// 13: a divider's value: its split's ratio in whole percent, rounded. nil: no split at `path`, or a ratio (outside
    /// data: a saved blob) that is not finite or not in [0, 1], refused before the Int conversion.
    func dividerPercent(_ path: [Int]) -> Int? {
        guard case let .split(_, r, _, _)? = layout.tree.locate(path[...], in: .zero)?.node, r.isFinite, r >= 0, r <= 1
        else { return nil }
        return Int((r * 100).rounded())
    }

    /// 13: the divider's adjustable action: its first side grows (`up`) or shrinks by 5 percent through setRatio (clamped
    /// at the minimum and [0.1, 0.9] as a drag is), adopted only when the layout differs, so saved once by the didSet
    /// (a drag under way is ended first by the willSet). Nothing for a path with no divider: the gate off, zoomed, too
    /// small, one pane or a size that is not finite (dividers(in:) is empty); nothing at the clamp (no save, no publish).
    /// R900-5b-q1: `sides`, the drawn divider's identity (Divider.sides): nothing when the split now at `path` is another
    /// one (a tree change not yet drawn); nil compares none.
    func nudge(_ path: [Int], up: Bool, in size: CGSize, sides: [[UUID]]? = nil) {
        guard dividers(in: size).contains(where: { $0.path == path && (sides == nil || $0.sides == sides) }),
              case let .split(_, r, _, _)? = layout.tree.locate(path[...], in: .zero)?.node,
              case let .success(l) = layout.setRatio(path: path, r + (up ? 0.05 : -0.05), minimum: paneMinimum,
                                                     in: CGRect(origin: .zero, size: size)), l != layout else { return }
        adopt(l)
        autosave()   // #1826
    }

    private(set) var store: AgentIslandStore? { didSet { drawnMemo = nil } }
    private(set) var visible = false
    private(set) var closed = false
    private var subscription: AnyCancellable?
    private(set) var clock: Timer?
    /// QA #626 INFO-4: the first row is picked once, on the window's first fill; a selected
    /// session that ends leaves nothing selected (the hint), never another conversation.
    private var filled = false
    /// #798: the input box, interrupt and prompt answers for the selected live session.
    let interaction = AgentWindowInteraction()
    /// #847 D2.3, #1471 b: a first message the island could not send, shown over its pane's terminal until
    /// Send or Dismiss (both drop the island's record) or the session ends. Never typed into the terminal by itself.
    /// #3293: `unknown`, one for another Mac that may have arrived.
    struct UnsentFirst: Equatable { let key: AgentSessionKey; let text: String; var unknown = false }
    @Published private(set) var unsentFirst: UnsentFirst?
    /// #3293: the first prompts to other Macs that did not arrive (a row hands in its own).
    var farDrafts = AgentRemoteStart.Drafts.shared
    /// #828: the folded sidebar sections (titles), per Mac across window close and relaunch.
    /// Folding hides rows only: the selection, its transcript and Return stay as they were.
    @Published private(set) var collapsed = EngineSettings.current.agentWindowCollapsedSections {
        didSet { if collapsed != oldValue { Preferences.agentWindowCollapsedSections = collapsed } }
    }
    /// #822: the window's terminal with the split gate off (one pane); attached only by `follow`.
    let windowTerminal = AgentTerminalController()
    /// #822: the focused pane's terminal. #1477 (spec 15 C, no singleton): with the split gate on every pane runtime has its
    /// own, and this is the focused pane's, so keys, find, font and focus act on that pane only. Gate off: the window's.
    var terminal: AgentTerminalController {
        guard AgentPaneLayout.splitsEnabled, let r = focusedRuntime else { return windowTerminal }
        return paneTerminal(r)
    }
    /// #1477: makes a pane's terminal (rows hand in a fake spawn and screen).
    var makeTerminal: () -> AgentTerminalController = { AgentTerminalController() }
    /// #1477 (11.2): the delay of an unfocused pane's attach rest (rows run it by hand).
    var paneAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
    }
    /// 11.2: "visible, shown, unfocused: attached after the 250 ms rest".
    static let attachRest: TimeInterval = 0.25
    /// #1477: the session each unfocused pane waits out its rest for (a pending rest is never restarted).
    private var restPending: [UUID: AgentSessionKey] = [:]
    /// #1477 (11.3): the conservative branch of the budget gate (the 6-surface harness needs a real dch, not run): at most
    /// 4 ATTACHED local terminal clients per window, the focused pane's always one of them.
    static let attachCap = 4
    /// #1477 (11.3, QA r1449 i2): shown unfocused Terminal panes left detached (over the cap, or the same session as a
    /// pane before them): their last frame and Connect, which focuses the pane (and so attaches it).
    @Published private(set) var connectPanes: Set<UUID> = []
    /// #1477 (11.3): when each pane was last focused (a counter): the least recently focused go over the cap first.
    private var focusedAt: [UUID: Int] = [:]
    private var focusTick = 0

    /// #1477: pane `r`'s own terminal, wired like the window's on first need.
    func paneTerminal(_ r: AgentPaneRuntime) -> AgentTerminalController {
        if let t = r.terminal { return t }
        let t = makeTerminal()
        wire(t)
        t.paneFocused = { [weak self, weak r] in r.map { self?.layout.focused == $0.pane } ?? false }
        r.terminal = t
        return t
    }

    /// Every terminal of this window: the window's and each pane's made so far.
    private var allTerminals: [AgentTerminalController] { [windowTerminal] + runtimes.values.compactMap(\.terminal) }

    /// #1477 (spec 15 C, 4.4): an Ended pane's terminal that still holds its last frame (gate on), drawn under "Ended".
    func keptFrame(_ pane: UUID) -> AgentTerminalController? {
        guard AgentPaneLayout.splitsEnabled, let r = runtimes[pane], r.ended != nil, let t = r.terminal, t.screen != nil
        else { return nil }
        return t
    }

    // Seams.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 }
    /// A pane runtime made after init (a new pane, a layout switch); tests give its transcript their seams. Called on the
    /// main actor, from the layout's didSet.
    var onNewRuntime: (AgentPaneRuntime) -> Void = { _ in }
    /// Open in terminal: the island's row click (focus the attached terminal, else
    /// open one, else copy the attach command).
    var openSession: (AgentSession) -> Void = { AgentIslandController.shared.jump($0, fromWindow: true) }
    /// The island controller the History verbs go to (tests: one with a fake runner).
    var island: () -> AgentIslandController = { .shared }
    /// A History row's Resume: the island's.
    lazy var resume: (DchHistoryRecord) -> Void = { [weak self] r in
        guard let self else { return }
        resumeStarted = island().resume(r, failed: { [weak self] in self?.resumeFailed(r) })
    }
    /// #1935: whether the last Resume verb started a job (false: a busy row or a closed gate); act() sets it true first, the
    /// default seams below set it from the island. A test's seam that runs nothing sets it false.
    var resumeStarted = true
    /// #1935: the resume of record `r` ended in failure: its pending follow goes (only that record's; a later resume's stays).
    func resumeFailed(_ r: DchHistoryRecord) { if pendingResume?.record == r.id { pendingResume = nil } }
    /// #829 G6-G8: Resume (no message), Pin/Unpin and Remove from History: the island's.
    lazy var resumeNoMessage: (DchHistoryRecord) -> Void = { [weak self] r in
        guard let self else { return }
        resumeStarted = island().resume(r, noMessage: true, failed: { [weak self] in self?.resumeFailed(r) })
    }
    lazy var pinRecord: (DchHistoryRecord) -> Void = { [weak self] in self?.island().pin($0) }
    /// #2452: a live row's Pin in History or Unpin from History: the island's.
    lazy var pinLive: (AgentSession) -> Void = { [weak self] in self?.island().pin(live: $0) }
    lazy var removeRecord: (DchHistoryRecord) -> Void = { [weak self] in self?.island().remove($0) }
    /// #897 (G9): "Agent Island Settings...": Settings on Agent Island's pane, through the extension host's one opener.
    var openIslandSettings: () -> Void = {
        LiveExtensionHostServices.shared.openSettings(extensionID: AgentWindowControls.islandExtensionID,
                                                      sectionID: AgentWindowControls.islandSectionID, anchor: nil)
    }

    /// #897 (G9): a sidebar "..." item: the island's own call on `island()`.
    func runSidebar(_ v: AgentSidebarVerb) {
        // R897-q1: Always allow ON asks first (the strip); nothing is written before its Turn on. OFF stays immediate.
        if v == .autoAllow, !EngineSettings.current.agentIslandAutoAllow { askingAlwaysAllow = true; return }
        if v == .newGroup { newGroup = NewGroupAsk(); return }   // #2062: the name field first
        if v == .stats { return openStats() }   // #2303
        if v == .map { return openMap() }   // #2905
        if v == .cleanup { return openCleanup() }   // #2965
        AgentWindowControls.runSidebar(v, island: island(), openSettings: openIslandSettings)
    }

    /// #2060: a group header's "\u{22EF}" item: the island's ask scoped to the group's rows.
    func runGroup(_ v: AgentSidebarVerb, name: String, rows: [AgentSession]) {
        // #2061: Colour ▸ stores the pick (nil: Automatic) as Settings saves the list; the island regroups and rewrites dch's lines.
        if case .newSessionInGroup(let g) = v { return openNewSession(group: g) }   // #2063
        if v == .stats { return openStats(.group(.named(name))) }   // #2303
        switch v {   // #2166: asked in place in the header
        case .renameGroup: return beginGroupEdit(.rename, name: name)
        case .groupPattern: return beginGroupEdit(.pattern, name: name)
        case .deleteGroup: return beginGroupEdit(.delete, name: name)
        default: break
        }
        if case .groupColor(let hex) = v {
            var list = storedGroups()
            guard let i = list.firstIndex(where: { $0.name == name }), list[i].color != hex else { return }
            list[i].color = hex
            saveGroups(list)
            // #2107: Settings' open group rows show the pick (its editor holds its own copy of the list).
            return NotificationCenter.default.post(name: .sessionGroupColorPickedInWindow, object: nil)
        }
        // #3191: `rows` are this Mac's alone (AgentSidebar.groupSessions); the question says so where others stand beside them.
        AgentWindowControls.runGroup(v, name: name, rows: rows, island: island(),
                                     onThisMac: sections.contains { $0.title == name && AgentSidebar.holdsFar($0) })
    }

    /// #2062: a row's Move to group item: the island's --group-set (nil: --auto), or New group… for this session.
    func runMove(_ v: AgentSidebarVerb, _ s: AgentSession) {
        switch v {
        case .moveToGroup(let g): setGroup(s, g, false)
        case .newGroup: newGroup = NewGroupAsk(session: s)
        default: break
        }
    }

    /// #2303: the open Stats view (nil: closed, and nothing runs). It covers the sidebar and the panes; the terminals stay.
    @Published private(set) var stats: AgentStatsModel?
    /// #2303 seams: the kit call's runner and the live kit bins (tests replace both; XCTest has no KitRuntimes).
    var statsRunner: AgentStatsRunning = AgentStatsProcessRunner()
    var statsBins: () -> [String] = { KitRuntimes.shared?.liveBins() ?? [] }

    /// #2303: Stats at `level`, with each sidebar group's current members (pattern matches plus manual moves) from the
    /// sidebar's own last build; the one kit call starts off main.
    func openStats(_ level: AgentStatsLevel = .overview) {
        stats?.stop()
        let sessions = built?.sessions ?? store?.sessions ?? []
        let groups = AgentStatsRequest.groups(sessions: sessions, groups: built?.inputs.groups ?? store?.sessionGroups ?? [])
        // #2349 (from #2348 G5): a session stats.py keys by its Claude id shows its app title
        let m = AgentStatsModel(level: level, groups: groups, tool: AgentStatsRequest.toolPath(bins: statsBins()), runner: statsRunner,
                                titles: AgentStatsRequest.titles(sessions: sessions))
        let opening = stats == nil
        if !covered { takeStatsKeys() }   // #2905: over the map the keys are taken already
        stats = m
        dropCovers(but: .stats)   // after `stats` is set, so that the panes are covered all the time
        if opening { statsLayoutChanged() }
        m.load()
    }

    /// #2372: the live kit bins changed (the launch restore finished): an open Stats view that found no tool opens again
    /// at its level with the bins read again; an open one with its tool, or none open, stays as it is.
    func kitBinsChanged() {
        guard let s = stats, s.tool == nil, AgentStatsRequest.toolPath(bins: statsBins()) != nil else { return }
        openStats(s.level)
    }

    /// #2326 seam: how the window's accessibility notice is posted (tests record it).
    var statsAXPost: (NSWindow, NSAccessibility.Notification) -> Void = { NSAccessibility.post(element: $0, notification: $1) }

    /// #2326 (QA INFO-3): Stats opened or closed: assistive apps drop the tree they read (the hidden panes', or Stats'),
    /// told on the next main turn, after SwiftUI drew the change. The keys' window, else this model's Agent Sessions window.
    private func statsLayoutChanged() {
        guard let w = statsKeysWindow() ?? (AgentsWindow.shared.model === self ? AgentsWindow.shared.window : nil) else { return }
        DispatchQueue.main.async { [weak self, weak w] in
            MainActor.assumeIsolated { if let self, let w { self.statsAXPost(w, .layoutChanged) } }
        }
    }

    /// #2303 seam: the window whose keys Stats takes (the focused pane's terminal's, else any pane's; tests set it).
    lazy var statsKeysWindow: () -> NSWindow? = { [weak self] in
        guard let self else { return nil }
        return self.webKeys?.pagesWindow ?? self.runtimes[self.layout.focused]?.terminal?.view?.window
            ?? self.runtimes.values.lazy.compactMap { $0.terminal?.view?.window }.first
    }
    /// #2303: who had the keys when Stats opened (a hidden terminal, a text field); given back on close.
    private(set) weak var statsKeys: NSResponder?

    /// #2303: the hidden panes give up the keys while Stats covers them, so no menu command (Paste) reaches a terminal
    /// under it. A field editor stands for its field.
    private func takeStatsKeys() {
        defer { webKeys?.drop() }   // #2849: the keys are Stats' now, also when that page ends under it
        guard let w = statsKeysWindow(), let r = w.firstResponder, r !== w else { return }
        if let t = r as? NSTextView, t.isFieldEditor { statsKeys = t.delegate as? NSView } else { statsKeys = r }
        w.makeFirstResponder(nil)
    }

    /// #2303: the keys go back only if they are still stranded (nobody, the window, its content view): a click
    /// elsewhere since keeps its place. #2972: a button of the cleanup page goes away with the page.
    private func giveStatsKeysBack() {
        let back = statsKeys
        statsKeys = nil
        guard let v = back as? NSView, let w = AgentWebKeys.window(of: v) else { return }
        let now = w.firstResponder
        if now == nil || now === w || now === w.contentView || now is CleanupKeyView { AgentWebKeys.back(to: v) }
    }

    /// #2303: a row's Stats item: that session's level, under the group the sidebar shows it in (else Ungrouped). Not a
    /// Claude session: the overview.
    func openStats(session s: AgentSession) {
        guard let name = AgentStatsRequest.claudeName(s) else { return openStats() }
        let groups = AgentStatsRequest.groups(sessions: built?.sessions ?? store?.sessions ?? [],
                                              groups: built?.inputs.groups ?? store?.sessionGroups ?? [])
        let g = groups.first { $0.members.contains(name) }.map { AgentStatsGroupRef.named($0.name) } ?? .ungrouped
        openStats(.session(g, name))
    }

    func closeStats() {
        guard stats != nil else { return }
        uncover()
    }

    /// #2905: something covers the sidebar and the panes: Stats, the agents map or (#2965) the cleanup, one at a time.
    /// Everything that hides, or keeps keys from, what is under them asks this.
    var covered: Bool { stats != nil || map != nil || cleanup != nil }

    /// #2965: what can cover the window.
    private enum Cover { case stats, map, cleanup }

    /// Ends whichever is open, but not `kept`, which was just opened over it.
    private func dropCovers(but kept: Cover? = nil) {
        if kept != .stats, let s = stats { stats = nil; s.stop() }
        if kept != .map, let m = map { map = nil; m.close() }
        if kept != .cleanup, let c = cleanup { cleanup = nil; c.stop() }
    }

    /// The open one closes and nothing comes in its place. `keysBack` false: the keys go somewhere else than to who had them.
    private func uncover(keysBack: Bool = true) {
        dropCovers()
        if keysBack { giveStatsKeysBack() } else { statsKeys = nil }
        if keysBack, selectedUnder { focusSelection() }
        selectedUnder = false
        statsLayoutChanged()
    }

    /// #2905: the open agents map (nil: closed, and nothing of it exists). It covers the window as Stats does and shares
    /// Stats' steps for the keys and the layout notice.
    @Published private(set) var map: AgentMapModel? { didSet { if map == nil { routed = nil } } }
    /// #3595: there only while the map is open.
    private var routed: AgentRoutedLook?
    /// The map's extension is on (AgentsWindow.mapOn tells it). Off: no way in, and an open map closes.
    @Published private(set) var mapOn = false
    /// Tests give one with their own pool and clock.
    var makeMap: () -> AgentMapModel = { AgentMapModel() }

    func setMapOn(_ on: Bool) {
        guard on != mapOn else { return }
        mapOn = on
        if !on { closeMap() }
    }

    func openMap() {
        guard mapOn, !closed, store != nil, map == nil else { return }
        let m = makeMap()
        m.settings = { [weak self] in self?.openPoolSettings() }
        if !covered { takeStatsKeys() }
        map = m
        dropCovers(but: .map)
        routed = AgentRoutedLook()
        m.open(mapRows(), shown: visible)
        lookAtRoutes()
        statsLayoutChanged()
    }

    func closeMap(keysBack: Bool = true) {
        guard map != nil else { return }
        uncover(keysBack: keysBack)
    }

    /// #2965: the open cleanup page (nil: closed). It covers the window as the map does.
    @Published private(set) var cleanup: CleanupModel?
    /// The same one, kept while it is closed, so that its answer is there when it is opened again. Made at the first opening.
    private(set) var keptCleanup: CleanupModel?
    /// Its extension is on (AgentsWindow.cleanupOn tells it). Off: no way in, and nothing of it is kept.
    @Published private(set) var cleanupOn = false
    /// Tests give their own: the real one walks folders.
    var cleanupFind: CleanupModel.Find = { await CleanupModel.proof().look($0, tell: $1) }
    /// #2972: the same for the one that takes a folder away.
    var cleanupRemove: CleanupModel.Remove = CleanupModel.engine

    func setCleanupOn(_ on: Bool) {
        guard on != cleanupOn else { return }
        cleanupOn = on
        if !on { letGoOfCleanup() }
    }

    func openCleanup() {
        guard cleanupOn, !closed, store != nil, cleanup == nil else { return }
        let c = keptCleanup ?? CleanupModel(sessions: { [weak self] in self?.built?.sessions ?? self?.store?.sessions ?? [] },
                                            reader: { [weak self] in self?.island().historyReader() ?? { nil } }, find: cleanupFind,
                                            remove: cleanupRemove)
        keptCleanup = c
        if !covered { takeStatsKeys() }
        cleanup = c
        dropCovers(but: .cleanup)
        statsLayoutChanged()
    }

    /// A look under way ends with it; an answer stays.
    func closeCleanup() {
        guard cleanup != nil else { return }
        uncover()
    }

    /// The extension or Agent Island went off, or the window closed.
    private func letGoOfCleanup() {
        closeCleanup()
        keptCleanup = nil
    }

    /// The sidebar's own last sessions and groups, as openStats takes them, and #3294 the other Macs' it is built from.
    private func mapRows() -> [AgentMapRow] {
        let far = remoteSessions
        let routes = routed?.yes ?? []
        return AgentMapRow.list(built?.sessions ?? store?.sessions ?? [], groups: built?.inputs.groups ?? store?.sessionGroups ?? [],
                                blocks: store?.agentBlocks ?? false, remote: far, remoteHosts: far.isEmpty ? [] : remoteHosts,
                                groupTabs: store?.groupTabs ?? true,
                                names: far.isEmpty ? [:] : AgentSidebar.hostNames(Set(far.map(\.host)).union(remoteHistory.map(\.host))),
                                // #3595: what dch counted is said as it is; the yes is for a session nobody says anything of.
                                isPooled: { $0.usage == nil && routes.contains($0.key) })
    }

    /// #3595: which of the sessions were started through the pool, while the map is open; an answer draws the map anew.
    private func lookAtRoutes() {
        routed?.look(built?.sessions ?? store?.sessions ?? [], read: island().readLiveRecords) { [weak self] in
            guard let self, let map = self.map else { return }
            map.update(self.mapRows())
        }
    }

    /// A tile's session is still there; #3294: one of another Mac while that Mac is listed with it.
    private func isListed(_ key: AgentSessionKey) -> Bool { store?.sessions.contains { $0.key == key } == true || farNow(key) != nil }

    /// #2905: a tile's click or Return: that session as a sidebar click selects it, with the keys. The map closes first, so
    /// that nothing covers the terminal that gets them. A session that ended meanwhile: nothing, and the map stays.
    func pickOnMap(_ key: AgentSessionKey) {
        guard map != nil, isListed(key) else { return }
        closeMap(keysBack: typingName)   // a name being typed keeps its field, as focusSelection leaves it too
        select(Self.liveRow(key))
        focusSelection()
    }

    /// #3226: the row of a session that the sidebar is asked to bring into view, selected or not; the sidebar takes it back.
    @Published private(set) var rowToShow: AgentSidebar.RowID?
    func rowIsShown() { rowToShow = nil }
    /// #3656: the sidebar's asks for `rowToShow`; nil while none waits.
    var rowAsk: AgentRowAsk?
    /// #3226: a tile's menu selected another session under the map: the terminal that had the keys is no longer shown, so at
    /// the close they go to the one that is.
    private var selectedUnder = false

    /// #3226: a verb of a live row's menu that asks, or opens a field, in what the map covers.
    static func asksInWindow(_ v: AgentWindowVerb) -> Bool {
        switch v {
        case .restart, .stop, .kill, .rename, .remove: true
        case .pin, .switchTo, .resume, .resumeNoMessage: false
        }
    }

    /// #3226: an entry chosen in the menu of `key`'s row (AgentRowMenu). With no map open it just runs. On the map, one that
    /// `uncovers` closes it first, so that its question, its field or its pane stands where the sidebar's menu puts it, and the
    /// row is brought into view; any other runs and the map stays. A session that ended meanwhile: nothing, and the map stays.
    func fromRowMenu(_ key: AgentSessionKey, uncovers: Bool = false, _ run: () -> Void) {
        guard map != nil else { return run() }
        guard isListed(key) else { return }
        guard uncovers else {
            let before = selection, hadKeys = statsKeys != nil
            run()
            if hadKeys, selection != before { selectedUnder = true }
            return
        }
        closeMap()
        run()
        let id = Self.liveRow(key)
        if newGroup.flatMap({ $0.session?.key ?? $0.far.map(AgentSidebar.key) }) == key, !sidebarShown { toggleSidebar() }   // its field is in the sidebar; as pickAnother
        guard sidebarShown else { return }
        if let s = sections.first(where: { $0.rows.contains { $0.id == id } }), isCollapsed(s.id) { setCollapsed(s.id, false) }
        if rowToShow == id { rowAsk?.again() } else { rowToShow = id }
    }

    /// #2905: a key while the map is open. False: the map is closed.
    func mapKey(_ k: AgentMapKey) -> Bool {
        guard let map else { return false }
        switch k {
        case .close: if map.limits != nil { map.closeLimits() } else { closeMap() }   // #3225: what is on top first
        case .move(let a): map.move(a)
        case .open:
            if let h = map.levelInFocus { map.toggleLimits(h) } else if let s = map.selected { pickOnMap(s) }
        }
        return true
    }

    /// #2303: a key while Stats is open; Escape (or Command-[) at the overview closes it. False: not a Stats key.
    func statsKey(_ k: AgentStatsKey) -> Bool {
        guard let stats else { return false }
        if !stats.perform(k) { closeStats() }
        return true
    }

    /// #2062: New group…'s name field in the sidebar; `session`, the row whose menu asked (moved into the group once added).
    struct NewGroupAsk: Equatable {
        var session: AgentSession? = nil
        /// #3344: the session of another Mac whose menu asked: the group is made there.
        var far: AgentSidebar.Remote? = nil
        var name = ""
        var refused: String? = nil
    }
    @Published var newGroup: NewGroupAsk?
    /// #2062 r3: who had the keys when the name field took them (the terminal, usually); its close gives them back.
    private(set) weak var newGroupKeys: NSResponder?
    /// The field took the keys from `prior`. A field editor stands for its field, read now: the window's one editor is
    /// the name field's next.
    func newGroupTookKeys(_ prior: NSResponder?) {
        if let t = prior as? NSTextView, t.isFieldEditor { newGroupKeys = t.delegate as? NSView } else { newGroupKeys = prior }
    }
    /// #2062: a name field is up (a session's or a layout's rename, New group…): the window's key chords stand down for it.
    var typingName: Bool { renaming != nil || layoutRenaming != nil || newGroup != nil || groupEdit.map { $0.kind != .delete } == true }
    /// #2062 seams: the island's --group-set (`configFirst`: dch's config is written before it runs, for a group just
    /// added); the stored list and its save as Settings saves it (the island regroups, then writes dch's group lines).
    lazy var setGroup: (AgentSession, String?, _ configFirst: Bool) -> Void = { [weak self] s, g, first in
        self?.island().setGroup(s, group: g, configFirst: first)
    }
    var storedGroups: () -> [SessionGroup] = { EngineSettings.current.agentIslandSessionGroups }
    lazy var saveGroups: ([SessionGroup]) -> Void = { [weak self] list in
        Preferences.editSessionGroups(list)
        self?.island().rowDetailsChanged()
    }

    /// #2062: the field's Create (or Return) and Cancel. A refused name stays in the field with its reason; an added
    /// group is stored with an empty pattern and, from a row's menu, that row is moved into it (one --group-set).
    func answerNewGroup(_ create: Bool) {
        guard let ask = newGroup else { return }
        guard create else { return endNewGroup() }
        if let far = ask.far {   // #3344
            if let why = addFarGroup(ask.name, for: far) { newGroup?.refused = why } else { endNewGroup() }
            return
        }
        switch AgentWindowControls.addingGroup(ask.name, to: storedGroups()) {
        case .failure(let f): newGroup?.refused = f.reason
        case .success(let list):
            endNewGroup()
            saveGroups(list)
            // #2062: the save's dch config write is debounced; this move writes it first, or dch has no such group yet.
            if let s = ask.session, let g = list.last { setGroup(s, g.name, true) }
        }
    }

    /// #2166: a group header's Rename…, Pattern… or Delete…, asked in place in that group's header (by its id, so a
    /// rename elsewhere keeps it on the right header). `text`: the field's first text (the name or the pattern);
    /// `refused`: Settings' reason for the last answer, shown under the header while the old value stays stored.
    struct GroupEdit: Equatable {
        enum Kind: Equatable { case rename, pattern, delete }
        let id: String
        let kind: Kind
        let name: String
        let text: String
        var refused: String? = nil
        /// #3344: the group of another Mac this is about (AgentRemoteGroups.swift); its `id` is the section's.
        var far: FarGroup? = nil
        /// The section whose header holds it.
        var section: String { far == nil ? AgentSidebar.groupFold(id) : id }
        /// The group as a label names it.
        var place: String { far.map { "\(name) on \($0.mac)" } ?? name }
    }
    @Published var groupEdit: GroupEdit?

    /// #2166: opens the edit for the stored group `name` (the header's title); a name no stored group has: nothing.
    func beginGroupEdit(_ kind: GroupEdit.Kind, name: String) {
        guard let g = storedGroups().first(where: { $0.name == name }) else { return }
        groupEdit = GroupEdit(id: g.id, kind: kind, name: g.name, text: kind == .pattern ? g.pattern : g.name)
    }

    /// #2166: the in-place edit's answer, once per ask: nil cancels (Escape, Cancel, the focus leaving), else Return's
    /// text (Delete: its button). The edit goes through Settings' editor (its rows, reason and saved list) over the
    /// stored list, so it refuses what Settings refuses with Settings' words and keeps the old value; a saved list goes
    /// through saveGroups (Settings' save) and Settings' open editor re-reads it. `asked`: the ask answered; another
    /// ask's late answer (another group's, or this group's other field going away) changes nothing.
    func answerGroupEdit(_ asked: GroupEdit, _ text: String?) {
        guard let ask = groupEdit, ask.id == asked.id, ask.kind == asked.kind, ask.far?.host == asked.far?.host else { return }
        if let far = ask.far { return answerFarEdit(ask, far, text) }   // #3344
        let id = ask.id
        guard let text else { groupEdit = nil; return }
        let stored = storedGroups()
        var editor = SessionGroupsEditor(stored)
        guard let i = editor.rows.firstIndex(where: { $0.id == id }) else { groupEdit = nil; return }   // gone meanwhile
        switch ask.kind {
        case .rename: editor.rows[i].name = text
        case .pattern: editor.rows[i].pattern = text
        case .delete: editor.remove(id)
        }
        if ask.kind != .delete, let why = editor.reason(editor.rows[i], stored: stored) {
            groupEdit?.refused = why
            return
        }
        groupEdit = nil
        let list = editor.saved(stored: stored)
        guard list != stored else { return }
        saveGroups(list)
        NotificationCenter.default.post(name: .sidekickPatternChangedExternally, object: nil)   // Settings' rows re-read it
    }

    /// #2070 n7: the field lost the keys (a click in the terminal, Tab): it ends as Cancel, as the rename fields end on
    /// the focus leaving (AgentLayoutNameField, AgentRenameField); the keys stay where they went.
    func newGroupLeft() {
        guard newGroup != nil else { return }
        newGroupKeys = nil
        endNewGroup()
    }

    /// #2062 r3: the field goes; the keys go back where they were (the window itself: no view has them).
    private func endNewGroup() {
        newGroup = nil
        let back = newGroupKeys
        newGroupKeys = nil
        if let v = back as? NSView { AgentWebKeys.back(to: v) } else if let w = back as? NSWindow { w.makeFirstResponder(nil) }
    }

    /// #2422: the History filter's text ("": no filter) and its field under the History header; this window's only (no
    /// preference, nothing kept across launches).
    @Published private(set) var historyQuery = ""
    @Published private(set) var historyFilterOpen = false
    /// #2422: the magnifier's click asks the field to take the keys, once: a field built again (a fold, the lazy list
    /// scrolling it back in) never takes them from the terminal.
    var historyFilterTakesKeys = false
    /// #2422: who had the keys before the field took them; Escape gives them back.
    private(set) weak var historyFilterKeys: NSResponder?

    /// #2422: the History header's magnifier: opens the field (it takes the keys), or closes an open one as Escape does.
    func toggleHistoryFilter() {
        if historyFilterOpen { return cancelHistoryFilter() }
        historyFilterTakesKeys = true
        historyFilterOpen = true
    }

    /// #2422: the field's text; the sidebar is built again from the store's values (no remote call).
    func filterHistory(_ query: String) {
        guard query != historyQuery else { return }
        historyQuery = query
        guard let s = store else { return }
        refresh(sessions: s.sessions, history: s.history, sort: s.sort, groups: s.sessionGroups, details: s.details,
                actions: s.actions)
    }

    func historyFilterTookKeys(_ prior: NSResponder?) {
        historyFilterTakesKeys = false
        if let t = prior as? NSTextView, t.isFieldEditor { historyFilterKeys = t.delegate as? NSView } else { historyFilterKeys = prior }
    }

    /// #2422: Escape: the filter cleared, the field closed, the keys back where they were.
    func cancelHistoryFilter() {
        let back = historyFilterKeys
        historyFilterKeys = nil
        historyFilterTakesKeys = false
        historyFilterOpen = false
        filterHistory("")
        if let v = back as? NSView { AgentWebKeys.back(to: v) }
    }

    /// #2422: the field lost the keys (a click elsewhere): an empty one closes; one with text stays, filtering.
    func historyFilterLeft() {
        historyFilterKeys = nil
        if historyQuery.isEmpty { historyFilterOpen = false }
    }

    /// R897-q1: the Always allow question is up in the sidebar (the store's question type cannot carry it: window state).
    @Published private(set) var askingAlwaysAllow = false

    /// R897-q1: the strip's answer. Turn on writes the setting as Settings does; Cancel (and Esc) writes nothing.
    func answerAlwaysAllow(_ yes: Bool) {
        guard askingAlwaysAllow else { return }
        askingAlwaysAllow = false
        if yes { AgentIslandPane.autoAllowToggled(true, island()) }
    }

    /// #897 (G9): the sidebar strip's answer to the store's question up now, through the island's confirm call.
    func answerStoreQuestion(_ yes: Bool) {
        guard let store, let q = AgentWindowControls.storeQuestion(store) else { return }
        AgentWindowControls.answer(q.kind, yes, island: island())
    }
    /// #2202: the sidebar's plan usage line opens (true) or closes the island's #1898 popover, through its one open path.
    func showPlanLimits(_ on: Bool) { island().showPlanLimits(on, sidebar: true) }
    /// #2202: the popover's link from the sidebar: the popover closes, then Settings at the Account pool pane (the island's opener).
    func openPoolSettings() {
        let c = island()
        c.showPlanLimits(false, sidebar: true)
        c.openPoolSettings()
    }
    /// Told when the window shows or hides, so the island keeps the store current
    /// (it holds activity-only lists back while nothing shows them).
    var onVisible: (Bool) -> Void = { AgentIslandController.shared.windowWatching = $0 }
    /// #2092: the focused pane or the session it shows changed (`old`, `new`), told at the end of the change (follow()),
    /// before the view update, so the window's X-ray drawer follows in the same pass (AgentsNSWindow.followXray). Only
    /// while visible: a hidden window's changes are told once, when it shows again (setVisible's follow()). #2366: this is
    /// also how the session a window opens on takes its X-ray drawer state (#2068): the wiring's `lastXrayShown` has no
    /// session (the first fill lands at setVisible(true), refresh runs only while visible), so its first follow() tells it.
    var xrayShownChanged: ((_ old: XrayShown, _ new: XrayShown) -> Void)? { didSet { lastXrayShown = xrayShown } }
    struct XrayShown: Equatable {
        let pane: UUID
        let target: XrayTarget?
    }
    /// The focused pane and its session, nil under the New session form (the drawer's target, toggleXray's rule).
    var xrayShown: XrayShown { XrayShown(pane: layout.focused, target: newSession == nil ? XrayTarget.of(selectedRow) : nil) }
    private var lastXrayShown: XrayShown?
    private func noteXrayShown() {
        guard visible, let tell = xrayShownChanged else { return }
        let now = xrayShown, old = lastXrayShown
        guard now != old else { return }
        lastXrayShown = now
        if let old { tell(old, now) }
        XrayPanels.shared.open[now.pane]?.tick()   // #2375: a drawer left open (its session shown again) re-reads and times now
    }
    /// The age clock: while visible the rows are rebuilt at least this often, so a row's age is never more than
    /// this behind (#1114: whole minutes, so at most one minute low, for at most this long past the minute).
    var ageInterval: TimeInterval = 30
    /// #2052: the Shells tab's Stop, `dch --stop-shell <name> <id> --json` (dch re-checks the shell and ends its tree;
    /// Prosper never signals a pid itself), through the island's bounded runner; none under XCTest.
    var stopShellRun: @Sendable (_ args: [String], _ env: [String: String], _ timeout: TimeInterval) -> Data? = { args, env, timeout in
        NSClassFromString("XCTestCase") == nil ? DchCommand.runIsland(args: args, env: env, timeout: timeout) : nil
    }
    /// #2495: the dch shim stop-shell and view-agent go through (nil: dch's argv through the seams above and below).
    var backendShim: @Sendable () -> DchShimBackend? = { SessionBackends.shim }
    /// #2052: the stop's bound, not `islandTimeout` (4 s): dch's --stop-shell re-checks the shell and waits for its process
    /// tree to end (about 3 s, longer under load), and killing dch mid-way can abort the stop.
    nonisolated static let stopShellTimeout: TimeInterval = 15
    /// #2052: what the row says when dch gave no answer inside `stopShellTimeout`: not a failure (the shell may well have
    /// stopped; the next list refresh drops its row if so).
    nonisolated static let stopShellNoAnswer = "dch did not answer in \(Int(stopShellTimeout)) s"
    /// #2052: stops one shell of the live local session `key` by its dch id, the run off main; nil once dch says it
    /// stopped, else the short reason the row shows after "Couldn't stop: ". A name or id dch would read as a flag never runs.
    func stopShell(_ key: AgentSessionKey, id: String) async -> String? {
        if Self.isFar(key) { return await farStopShell(key, id: id) }   // #3291
        guard !key.name.isEmpty, !key.name.hasPrefix("-"), !id.isEmpty, !id.hasPrefix("-") else { return "not a shell dch can name" }
        // #2495: a dch shim's `stop-shell NAME ID` when its `info` lists it (else refused, nothing runs); an error object's message.
        if let shim = backendShim() {
            guard shim.offers("stop-shell") else { return AgentIsland.shimRefusal }
            let out = await Task.detached(priority: .utility) { shim.run(["stop-shell", key.name, id], dir: key.dir, timeout: Self.stopShellTimeout)?.out }.value
            if let e = out.flatMap(DchShimBackend.decodeError) { return e.message.isEmpty ? e.code : OutsideText.shown(e.message, max: 60) }
            return Self.stopShellReason(out)
        }
        let run = stopShellRun, args = ["--stop-shell", key.name, id, "--json"]
        let env = DchHere.env(AgentIsland.listEnv(dir: key.dir), dir: key.dir, args: args)   // #3298
        return Self.stopShellReason(await Task.detached(priority: .utility) { run(args, env, Self.stopShellTimeout) }.value)
    }
    /// #2052: dch's one `--json` line `{"name","id","result":"ok|failed","reason"}`: nil for "ok"; else its reason, or
    /// what went wrong (no answer in the runner's bound, or not that line).
    nonisolated static func stopShellReason(_ out: Data?) -> String? {
        guard let out else { return stopShellNoAnswer }
        guard out.count <= 4096, let o = JSONDepth.object(out) as? [String: Any], let r = o["result"] as? String
        else { return "unexpected answer from dch" }
        if r == "ok" { return nil }
        let raw = o["reason"] as? String ?? ""
        let why = OutsideText.shown(stopShellWords[raw] ?? raw, max: 60)
        return why.isEmpty ? "dch could not stop it" : why
    }
    /// #2220: the reason codes dch's README lists for `--stop-shell`, in plain words; any other code stays as dch said it.
    nonisolated static let stopShellWords: [String: String] = [
        "no_session": "no such session",
        "old_master": "the session's dch is too old",
        "not_claude": "no live Claude in the session",
        "no_shell": "the shell already ended",
        "changed": "the shell changed, try again",
        "survived": "its processes did not end",
    ]
    /// #2053: the Agents tab's switch, `dch --view-agent <name> <id|main> --json` (dch drives Claude Code's own /tasks
    /// dialog; Prosper sends no key itself), through the island's bounded runner; none under XCTest.
    var viewAgentRun: @Sendable (_ args: [String], _ env: [String: String], _ timeout: TimeInterval) -> Data? = { args, env, timeout in
        NSClassFromString("XCTestCase") == nil ? DchCommand.runIsland(args: args, env: env, timeout: timeout) : nil
    }
    /// #2222: dch 1.232.0's own hard total cap on `--view-agent`, in seconds: navigation stops at 9 s and its close rule
    /// runs inside the rest, then dch answers `timeout` (the cap in `detail`).
    nonisolated static let dchViewAgentCap: TimeInterval = 12
    /// #2053: the switch's bound, not `islandTimeout` (4 s); a normal switch takes about a second. #2222: dch 1.232.0 caps
    /// `--view-agent` at dchViewAgentCap (12 s) with its close rule inside, so 15 s sits above dch's own end and Prosper
    /// never kills dch mid-drive (which could leave the /tasks dialog open). An older dch has no cap: past 15 s it is
    /// killed as before. A SIGTERM to dch 1.232.0 runs the close rule and answers `interrupted`, read as any refusal.
    nonisolated static let viewAgentTimeout: TimeInterval = 15
    /// #2053: what the drawer says when dch gave no answer inside `viewAgentTimeout`: not a failure (the view may well
    /// have switched).
    nonisolated static let viewAgentNoAnswer = "dch did not answer in \(Int(viewAgentTimeout)) s"
    /// #2346: dch 1.254.0 refuses `--view-agent` on a Claude Code version it was not verified on (no key sent).
    nonisolated static let viewAgentUnverified = "dch has not been checked with this Claude Code version"
    /// #2053: switches the main view of the live local Claude session `key` to its subagent `id`, or back to main (nil),
    /// the run off main. A name or id dch would read as a flag, an empty one, or a subagent id that reads as `main`
    /// never runs.
    func viewAgent(_ key: AgentSessionKey, id: String?) async -> XrayAgentView {
        if Self.isFar(key) { return await farViewAgent(key, id: id) }   // #3291
        guard !key.name.isEmpty, !key.name.hasPrefix("-") else { return .refused("not a session dch can name") }
        if let id { guard !id.isEmpty, !id.hasPrefix("-"), id != "main" else { return .refused("not an agent dch can name") } }
        // #2495: a dch shim's `view-agent NAME (ID|main)` when its `info` lists it, else refused (nothing runs).
        if let shim = backendShim() {
            guard shim.offers("view-agent") else { return .refused(AgentIsland.shimRefusal) }
            let target = id ?? "main"
            let out = await Task.detached(priority: .utility) { shim.run(["view-agent", key.name, target], dir: key.dir, timeout: Self.viewAgentTimeout)?.out }.value
            if let e = out.flatMap(DchShimBackend.decodeError) { return .refused(OutsideText.shown(e.message.isEmpty ? e.code : e.message, max: 40)) }
            return Self.viewAgentResult(out, target: target)
        }
        let run = viewAgentRun, args = ["--view-agent", key.name, id ?? "main", "--json"]
        let env = DchHere.env(AgentIsland.listEnv(dir: key.dir), dir: key.dir, args: args)   // #3298
        return Self.viewAgentResult(await Task.detached(priority: .utility) { run(args, env, Self.viewAgentTimeout) }.value,
                                    target: id ?? "main")
    }
    /// #2053: dch's one `--json` line `{"name","result":"switched|already_main|refused","reason","detail"}`.
    nonisolated static func viewAgentResult(_ out: Data?, target: String) -> XrayAgentView {
        guard let out else { return .unanswered }
        guard out.count <= 4096, let o = JSONDepth.object(out) as? [String: Any], let r = o["result"] as? String
        else { return .refused("unexpected answer from dch") }
        let reason = (o["reason"] as? String).map { OutsideText.shown($0, max: 40) } ?? ""
        // #2385: dch 1.275.0's Main-row timeout reads "<why> (focus read as N, row M); focus back on the composer" (or
        // "; the focus may not be on the composer"): the debug figures dropped and room kept so the focus outcome shows
        // #2387: dch 1.275.0+ ends a refusal's detail with its dialog_open token when it could not close the subagent
        // task list: stripped, and said in words last (the detail keeps the rest of the 100 characters)
        let (plain, dialogOpen) = viewAgentDialogOpen(viewAgentDetail((o["detail"] as? String) ?? ""))
        let main = OutsideText.shown(plain, max: 100).contains("view moved to main")
        let detail = dialogOpen
            ? (plain.isEmpty ? viewAgentDialogNote : OutsideText.shown(plain, max: 100 - viewAgentDialogNote.count - 2) + "; " + viewAgentDialogNote)
            : OutsideText.shown(plain, max: 100)
        switch r {
        case "switched": return .shown(target)
        case "already_main" where target == "main": return .shown("main")
        // #2318: dch #831 (coordinator): `dialog_open` on a busy turn left /tasks for the turn's end, read as busy
        case "refused" where reason == "busy" || reason == "dialog_open": return .busy
        case "refused" where reason == "unverified": return .refused(viewAgentUnverified)
        case "refused":
            // dch's close rule after a refusal can take the view to main; its detail then says so
            return .refused(detail.isEmpty ? (reason.isEmpty ? "dch could not switch" : reason) : detail,
                            main: main)
        default: return .refused("unexpected answer from dch")
        }
    }
    /// #2385: `d` less dch's " (focus read as N, row M)" figures (the first such part only), else `d` as is.
    nonisolated static func viewAgentDetail(_ d: String) -> String {
        guard let r = d.range(of: " (focus read as "), let end = d[r.upperBound...].firstIndex(of: ")") else { return d }
        return String(d[..<r.lowerBound] + d[d.index(after: end)...])
    }
    nonisolated static let viewAgentDialogNote = "the task list may still be open in the terminal"
    /// #2387: `d` less a trailing dialog_open token (dch 1.277.0 "<detail>; dialog_open", 1.275.0 "dialog_open (Esc not
    /// verified on <x>)") and whether one was there. A token inside the text, or a reason, is not touched.
    nonisolated static func viewAgentDialogOpen(_ d: String) -> (String, Bool) {
        var t = d.trimmingCharacters(in: .whitespaces)
        let token = "dialog_open"
        var cut = t.hasSuffix(token) ? t.index(t.endIndex, offsetBy: -token.count) : nil
        if cut == nil, t.hasSuffix(")"), let r = t.range(of: token + " (Esc not verified on ", options: .backwards) { cut = r.lowerBound }
        // the token stands alone: at the start or after a "; " or a space, never the tail of another word
        guard let cut, cut == t.startIndex || [";", " "].contains(t[t.index(before: cut)]) else { return (d, false) }
        t = String(t[..<cut])
        while let l = t.last, l == ";" || l == " " { t.removeLast() }
        return (t, true)
    }
    /// #3284: the list of the other Macs' sessions; the app hands every window the same one. The names below are the ones
    /// this window and its tests use of it.
    let remotes: AgentRemoteSessions
    static let remoteEvery = AgentRemoteSessions.remoteEvery, remoteIdleMax = AgentRemoteSessions.remoteIdleMax
    static let remoteHistoryEvery = AgentRemoteSessions.remoteHistoryEvery, remoteHistoryArgs = AgentRemoteSessions.remoteHistoryArgs
    var remoteSessions: [AgentSidebar.Remote] { farGroupEdits.shown(farActions.shown(remotes.remoteSessions)) }
    /// #3283: Rename, Stop and End of a session of another Mac.
    let farActions = AgentRemoteActions()
    /// #3344: the changes of groups of other Macs.
    let farGroupEdits = AgentRemoteGroups()
    var remoteHosts: [AgentRemoteList.Host] { farGroupEdits.shown(remotes.remoteHosts) }
    var remoteHistory: [AgentSidebar.RemoteRecord] { remotes.remoteHistory }
    var remoteGap: TimeInterval { remotes.remoteGap }
    var remoteCalls: Int { remotes.remoteCalls }
    var remoteFollowStarts: Int { remotes.remoteFollowStarts }
    var remoteRun: @Sendable (_ args: [String], _ env: [String: String]) -> Data? {
        get { remotes.remoteRun } set { remotes.remoteRun = newValue }
    }
    var remoteHistoryRun: @Sendable (_ args: [String], _ env: [String: String]) -> Data? {
        get { remotes.remoteHistoryRun } set { remotes.remoteHistoryRun = newValue }
    }
    var remoteOffMain: Bool { get { remotes.remoteOffMain } set { remotes.remoteOffMain = newValue } }
    var remoteClock: () -> TimeInterval { get { remotes.remoteClock } set { remotes.remoteClock = newValue } }
    var remoteAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void {
        get { remotes.remoteAfter } set { remotes.remoteAfter = newValue }
    }
    var remoteFollowVersion: @Sendable () -> [Int]? {
        get { remotes.remoteFollowVersion } set { remotes.remoteFollowVersion = newValue }
    }
    var remoteFollowStart: (_ args: [String], _ env: [String: String],
                            _ onData: @escaping @Sendable (Data) -> Void,
                            _ onExit: @escaping @Sendable (Int32) -> Void) -> AgentRemoteFollowHandle? {
        get { remotes.remoteFollowStart } set { remotes.remoteFollowStart = newValue }
    }
    /// #1324 (b): dch's DCH_AGENT_TIMEOUT_MS (600 s) plus margin, the #836 Round 2 bound for --revive; an idle bound
    /// (DchActionRunner: each NDJSON line restarts it).
    nonisolated static let remoteReviveBound: TimeInterval = 660
    /// #1324 (b): a remote record's Resume, a dch call of its own on the island's shared action runner (never the
    /// list's call or stream), keyed by the record's id under "@" + host, so it never meets a local job; false: the key
    /// is busy and nothing ran. None under XCTest. `done` runs on the runner's thread.
    var remoteVerb: (_ key: AgentSessionKey, _ dch: String, _ args: [String],
                     _ done: @escaping @Sendable (DchActionResult) -> Void) -> Bool = { key, dch, args, done in
        NSClassFromString("XCTestCase") == nil
            && DchActionRunner.shared.start(key, path: dch, args: args, bound: AgentRemoteActions.recordBound(args),
                                            env: { AgentIsland.listEnv(dir: DchCommand.defaultSocketDir) }, done: done)
    }
    /// #3293: a start on another Mac with a prompt or a new group, off main; none under XCTest. The events come from any thread.
    var remoteStart: (_ job: AgentRemoteStart.Job, _ stop: AgentRemoteStart.Stop,
                      _ event: @escaping @Sendable (AgentRemoteStart.Event) -> Void) -> Void = { job, stop, event in
        if NSClassFromString("XCTestCase") == nil { AgentRemoteStart.offMain(job, stop, event) }
    }
    /// #3293: those under way, until the prompt's outcome.
    var remoteStarts: [AgentSessionKey: AgentRemoteStart.Stop] = [:]
    /// #1324 (c): a remote Resume's row text (the island's words), by record id: the island keeps only its own records'.
    @Published private(set) var remoteResumeText: [AgentSessionKey: String] = [:]
    /// #829: Restart agent, Stop and Kill: the island's controller methods (its gates, runner
    /// keys, busy refusal and row texts). True: the job started.
    /// #2786: a Restart's `launch` is ctl's model and effort; the window's own passes none.
    lazy var restartSession: (AgentSession, AgentIsland.ClaudeLaunch) -> Bool = { [weak self] s, launch in
        self?.island().restart(s, sayBusy: true, launch: launch) ?? false
    }
    var stopSession: (AgentSession) -> Bool = { AgentIslandController.shared.stop($0, sayBusy: true) }
    var killSession: (AgentSession) -> Bool = { AgentIslandController.shared.kill($0) }
    /// #829 G4: Rename's `dch -m`, on the island's controller (its runner key and the row's dir env).
    var renameSession: (AgentSession, String) -> Bool = { AgentIslandController.shared.rename($0, alias: $1) }
    /// G4: the live session whose header title is a text field now. Dropped by a selection change,
    /// an ask, Return, Esc and the field losing focus. While set, the window's shortcuts stand down.
    /// #853 (QA #693 INFO-1): the edit itself, its typed text included, so a field the header builds
    /// anew (a ViewThatFits variant swap) carries on with it.
    @Published private(set) var renameEdit: AgentRenameEdit?
    var renaming: AgentSessionKey? { renameEdit?.key }
    /// R901-s3-b (tests): the session rename field's state set without ask()'s select: no session verb, no attach.
    func openRenameField(_ edit: AgentRenameEdit) { renameEdit = edit }
    /// #901 B3 step 4b (8.1): the Layouts row whose name is an inline field now; nil: none. Set only with the gate on.
    @Published private(set) var layoutRenaming: UUID?
    /// #829 (R5): the question the confirm strip shows; dropped by a selection change.
    @Published private(set) var confirming: AgentWindowConfirm?
    /// QA #665 INFO-6: an answer a gate refused since the question; dropped by a selection change or the next ask.
    @Published var refusal: AgentWindowRefusal?   // #1935: internal set (a test seam leaves one)
    /// #831 B1 (4.4 M1, replaces #829 G2's hold): the focused pane's session ended while its transcript ran: the pane
    /// keeps that session's last live row and its blocks (the transcript suspended), display only, until resolve
    /// first gives its own record (one swap), a new session takes the name, or the pane is retargeted or closed.
    /// B1 step 2: the focused pane's runtime's (each pane keeps its own).
    var ended: (target: PaneTarget, row: AgentSidebar.Row)? { focusedRuntime?.ended }
    /// The focused pane's content as of the last resolve.
    var content: PaneContent? { focusedRuntime?.content }
    /// The values of the publish being handled: the store's @Published still hold the old ones inside the sink.
    private var publishing: (sessions: [AgentSession], history: [DchHistoryRecord])?
    /// dch writes a record each minute: a Stop or Kill's record has ended by then, with slack.
    static let recordSlack: TimeInterval = AgentPaneLayout.recordSlack
    /// #829 G8, #1929 (operator 2026-11-24): a record the window removed (its id): once its row is gone, every pane that
    /// showed it (`removingPanes`) closes, or goes empty when it is the only pane; never another record. A manual pick drops it.
    private(set) var removing: AgentSessionKey?
    /// #1929: the panes that showed `removing` when it was confirmed (a `.session` pane on its own record, 4.5, too);
    /// only a pane still holding the same target closes.
    private var removingPanes: [Pane] = []
    /// Counts sidebar rebuilds (tests: nothing rebuilds after close).
    private(set) var refreshes = 0
    /// #1634: counts full `AgentSidebar.sections` builds (an activity-only list re-ages the rows instead).
    private(set) var sectionBuilds = 0
    /// #1634: what the last refresh read, the sessions apart (only their activity may move without a build).
    private struct SidebarInputs: Equatable {
        let blocks: Bool   // #2790: the switch: a flip rebuilds
        let history: [DchHistoryRecord], sort: AgentIslandSort, groups: [SessionGroup], details: AgentIslandRowDetails
        let actions: [AgentSessionKey: String], remote: Int   // #3190: `remoteContent`, which new times leave as it is
        let remoteHosts: [AgentRemoteList.Host], remoteHistory: [AgentSidebar.RemoteRecord]   // #3189
        let hideEmptyGroups: Bool   // #2106: a Settings flip rebuilds
        let historyQuery: String   // #2422: a filter's edit rebuilds
        let groupTabs: Bool   // #3191: a Settings flip rebuilds
        let farActions: Int   // #3283: AgentRemoteActions.version
        let farGroups: Int   // #3344: AgentRemoteGroups.version
        let farEdit: String?   // #3379: the section of the open field for a group of another Mac: held, or let go
    }
    private var built: (sessions: [AgentSession], inputs: SidebarInputs)?

    private var askSubscription: AnyCancellable?
    private var planSubscription: AnyCancellable?
    /// 5.2: what the ask and plan sinks are bound to: the focused pane, its model, its resolved row.
    private struct Bound: Equatable {
        let pane: UUID
        let row: AgentSidebar.RowID?
        let ended: Bool
    }
    private var bound: Bound?
    /// R1193-6: the bound model itself, compared with ===: a switch frees the old models before it makes the new
    /// ones, so a new model can take a freed one's address (an ObjectIdentifier would compare equal).
    private weak var boundModel: AgentTranscriptModel?

    init(lastLive home: AgentLastLiveHome = AgentLastLiveHome(), layouts d: UserDefaults? = nil,
         remotes: AgentRemoteSessions? = nil) {
        self.remotes = remotes ?? AgentRemoteSessions()   // its own: a test's
        lastLiveHome = home
        layoutDefaults = d
        // 8.1: the window loads the store when it opens, never at app launch. Nothing is written here: a repaired or
        // multi-pane blob (15.0) stays as stored until a change. R1193-3: sights of panes in no stored layout go; an
        // inactive layout's panes keep theirs (only temporarily absent).
        if let d {
            let s = EngineSettings(store: d).agentWindowLayouts
            layouts = s
            lastLiveHome.map = AgentPaneLayout.pruned(home.map, keeping: s)
            if let l = s.activeLayout { layout = l }
        }
        for p in layout.panes { runtimes[p.id] = AgentPaneRuntime(pane: p.id) }
        if !sidebarShown { keyFocus = .pane }   // #900 B2 step 4: made hidden (the saved choice), the panes take the keys
        wire(windowTerminal)
        // #831 B1 (4.3): every interaction action re-resolves the focused pane (main actor: called from its actions).
        interaction.resolveFocused = { [weak self] in self?.focusedLive }
        rebind()
        self.remotes.join(self, as: .window)
        farActions.changed = { [weak self] in self?.farChanged($0, ended: $1) }   // #3283
        farActions.pinned = { [weak self] in self?.store?.livePins[$0] = $1 }   // #3289
    }

    /// 5.2 (R6.2): the ask and plan sinks follow the focused pane's transcript model: re-subscribed on a change of
    /// focus, of that pane's model, or of its resolved content, so another pane's question never reaches the input.
    /// Subscribing delivers the model's current values at once (step 2 of 5.2). Both sinks run on the main actor:
    /// `pendingAsk` / `pendingPlan` are set by the @MainActor transcript model, and Published sends on the setter's thread.
    private func rebind() {
        let f = closed ? nil : focusedRuntime
        let now = f.map { Bound(pane: $0.pane, row: Self.resolvedRow($0.content), ended: $0.ended != nil) }
        guard now != bound || f?.transcript !== boundModel else { return }
        bound = now
        boundModel = f?.transcript
        // #798: the transcript's pending AskUserQuestion is what a question form is checked against.
        askSubscription = f?.transcript.$pendingAsk.sink { [weak self] ask in
            MainActor.assumeIsolated { self?.interaction.ask = ask }
        }
        // #802: and the pending ExitPlanMode is what a plan approval is checked against.
        planSubscription = f?.transcript.$pendingPlan.sink { [weak self] plan in
            MainActor.assumeIsolated { self?.interaction.plan = self?.withConfigDir(plan) }
        }
    }

    /// #1092: a plan kept in a file gets the focused live session's "config_dir" from dch's own live record (the
    /// controller's readLiveRecords seam, none under XCTest), never from the transcript or the screen. No record, no
    /// controller or "": the default <home>/.claude/plans. Read only while a plan file is pending (a few lstats).
    private func withConfigDir(_ p: AgentPlanInput?) -> AgentPlanInput? {
        guard var p, p.plan == nil, let s = focusedLive, let c = interaction.controller else { return p }
        p.configDir = c.readLiveRecords([s]).first { $0.key == s.key }?.agent?.configDir ?? ""
        return p
    }

    /// 11.2: a runtime per pane of the active layout. A layout switch frees every runtime of the old layout (stopped
    /// before any new one starts; pane ids are unique per layout only, so none is reused across layouts); within a
    /// layout a closed pane's runtime is stopped and freed, a new pane gets a fresh one.
    private func syncRuntimes(switched: Bool) {
        guard !closed else { return }
        let ids = Set(layout.order)
        for (id, r) in runtimes where switched || !ids.contains(id) {
            r.transcript.stop()
            r.terminal?.attach(nil)   // 11.2: closing a pane terminates its client; the dch session is untouched
            restPending[id] = nil
            focusedAt[id] = nil
            runtimes[id] = nil
        }
        for id in layout.order where runtimes[id] == nil {
            let r = AgentPaneRuntime(pane: id)
            runtimes[id] = r
            onNewRuntime(r)
        }
    }

    /// The window model's answers a terminal asks for (the window's and, #1477, each pane's).
    private func wire(_ terminal: AgentTerminalController) {
        terminal.keptPeers = { [weak self] in self?.allTerminals ?? [] }   // #1790: one kept cap per window
        terminal.isLive = { [weak self] key in self?.store?.sessions.contains { $0.key == key } ?? false }
        // OQ-66: an OSC 52 write needs the session to be the focused pane's, live now (4.3: resolved at the write).
        // #3282: or the focused pane's session of another Mac, listed now; its key ("@" + host) is never a local one's.
        terminal.isSelected = { [weak self] key in
            guard let self else { return false }
            // #3284: the rows kept of a list nobody wants are not listed now.
            return focusedLive?.key == key || !closed && focusedRemote.map(AgentSidebar.key) == key && remotes.listsNow(key)
        }
        // #1480: a relative file link resolves against the live session's folder (a remote key is in no store row).
        terminal.cwd = { [weak self] key in self?.store?.sessions.first { $0.key == key }?.cwd }
        // #2484: and, when that misses, against the latest cwd of a pane transcript showing the same session.
        terminal.transcriptCwd = { [weak self] key in
            self?.runtimes.values.first { $0.transcript.source?.key == key && $0.transcript.cwd != nil }?.transcript.cwd
        }
        // #1953: the command pill's Run goes the composer's way, on the pane's own session (its live row, any pane)
        terminal.runOff = { [weak self] key in
            guard let self else { return AgentWindowText.notRunning }
            return interaction.runOff(liveSession(key))
        }
        terminal.run = { [weak self] key, command, tell in
            guard let self else { return }
            interaction.run(command, session: liveSession(key), tell: tell)
        }
        terminal.transcriptPath = { [weak self] key in self?.liveSession(key)?.transcriptPath }   // #2393
        terminal.remoteEntry = { [weak self] in self?.remoteHostNow($0) }   // #3295
        terminal.remoteHidden = { [weak self] in self?.remoteHostsHidden ?? false }   // #3346
        terminal.farFileCall = { [weak self] key in   // #3292
            self?.farCall(XrayTarget.of(key: key), minimum: AgentFarFile.minimum) ?? .failure(.init(words: AgentWindowText.notRunning))
        }
        terminal.macName = { [weak self] host in   // #3280: as `build` names the rows' Macs
            guard let self else { return AgentSidebar.shortHost(host) }
            return AgentSidebar.hostNames(Set(remoteSessions.map(\.host)).union(remoteHistory.map(\.host)))[host] ?? AgentSidebar.shortHost(host)
        }
    }

    /// #1953: a pane's session by key, live rows only (focusedLive's rule: listed in the store now, the window open).
    func liveSession(_ key: AgentSessionKey?) -> AgentSession? {
        guard !closed, let key else { return nil }
        return store?.sessions.first { $0.key == key }
    }

    /// #896: each terminal's session pty size and clients from this list (the Fit here chip); a remote key has no row.
    private func feedPty(_ sessions: [AgentSession]) {
        for t in allTerminals {
            let p = t.key.flatMap { k in sessions.first { $0.key == k }?.pty }
            if t.sessionPty != p { t.sessionPty = p }
        }
    }

    /// The window's active layout replaced: a layout switch, or a focus or tree change (saved, 8.1). Only tests call it
    /// before B2/B3 route verbs, with multi-pane layouts built under the split gate (15.0).
    func adopt(_ l: PaneLayout) {
        guard !closed else { return }
        let moved = l.focused != layout.focused
        if moved, !keysStay { dropAwaitedRow() }   // #3296: another pane or layout
        // #900 B2 step 6b2d (3.1 :224): a focus change or another set of panes drops the pane refusal. Gate on only, and a
        // write only when one is set: a gate-off person never sees a publish from here.
        if AgentPaneLayout.splitsEnabled, paneRefusal != nil, moved || l.order != layout.order { paneRefusal = nil }
        layout = l
        follow()
        // #900 B2 step 6b2b (7.2, R1196-1): the keys follow the focused pane: every pane focus action (a click, the pane
        // keys and menu, close pane) sets keyFocus .pane first. After follow(): the terminal's attach drops older asks.
        if moved, AgentPaneLayout.splitsEnabled, keyFocus == .pane { focusSelection() }
    }

    /// 8.1 Delete (B3 routes it): refused on the last layout, or with no store. R899-3: the deleted layout's sights go
    /// (the other layouts keep theirs); a deleted active layout hands over to the MRU's next, which is adopted.
    @discardableResult
    func deleteLayout(_ id: UUID) -> PaneRefusal? {
        dragEnded()   // R900-5a-1: before the store is read and replaced, so the drag's save cannot bring a deleted layout back
        guard !closed, let s = layouts else { return .noSuchLayout }
        switch s.deleting(id) {
        case let .failure(r):
            return r
        case let .success(out):
            autosave(out)
            if let r = layoutRenaming, !out.layouts.contains(where: { $0.id == r }) { layoutRenaming = nil }   // R901-s4b-q2
            lastLive = AgentPaneLayout.pruned(lastLive, keeping: out)
            if let next = out.activeLayout, next.id != (parked ?? layout).id { parked = nil; adopt(next) }
            return nil
        }
    }

    /// #901 B3 step 1, 8.1 New (B3 step 4 draws it): one empty pane, name nil (automatic), appended and made active.
    /// Refused as a value, nothing made or written: with the split gate off (.layoutsOff), at 9 layouts (.layoutCap,
    /// N1217-b: never made and dropped later), with no store loaded or the window closed (.noSuchLayout).
    @discardableResult
    func newLayout() -> PaneRefusal? { addLayout { _ in .single() } }

    /// 8.1 Duplicate: a copy of `id` with fresh layout and pane ids (`duplicated`), named by `duplicateName`, appended and
    /// made active. Refused as `newLayout`, and .noSuchLayout for an id the store does not hold.
    @discardableResult
    func duplicateLayout(_ id: UUID) -> PaneRefusal? {
        addLayout { s in s.layouts.first { $0.id == id }.map { $0.duplicated(name: s.duplicateName(of: $0.name)) } }
    }

    /// #1700: the single-pane view is not a layout, so a change to its panes (`l`) is saved as a new
    /// layout (addLayout: the view's layout left, the parked one stays saved); at 9 layouts the notice says so.
    /// #1722: false when no layout was made (the cap, the notice set): the caller's after-success steps do not run.
    @discardableResult
    private func unpark(_ l: PaneLayout) -> Bool {
        guard let r = addLayout({ _ in l }) else { return true }
        paneRefusal = r
        return false
    }

    /// New and Duplicate: the whole store is written once (explicitly, so a layout made while the island is off is saved
    /// and the re-adopt in bind(store) keeps it), then the new layout is adopted (a switch: the old runtimes stop before
    /// the new pane's starts, 11.2); adopt's own autosave finds the store equal and writes nothing. Main actor; `make`
    /// runs synchronously here.
    private func addLayout(_ make: (PaneLayoutStore) -> PaneLayout?) -> PaneRefusal? {
        guard AgentPaneLayout.splitsEnabled else { return .layoutsOff }
        dragEnded()   // R900-5a-1: the drag's save lands before the store is read and replaced
        guard !closed, let s = layouts, let l = make(s) else { return .noSuchLayout }
        switch s.adding(l).flatMap({ $0.activate(l.id) }) {
        case let .failure(r):
            return r
        case let .success(out):
            autosave(out)
            parked = nil
            adopt(l)   // #1895: "+" makes one empty pane, focused: it takes the next pick

            return nil
        }
    }

    /// 8.1 Rename: the name cleaned and bounded (`PaneLayoutStore.cleanName`); empty returns to automatic. One write when
    /// the cleaned name differs, none when it does not. The active layout keeps its panes in memory (only the name
    /// changes there), so a rename while the island is off never brings back what bind(nil) emptied.
    @discardableResult
    func renameLayout(_ id: UUID, to raw: String?) -> PaneRefusal? {
        guard AgentPaneLayout.splitsEnabled else { return .layoutsOff }
        dragEnded()
        guard !closed, var s = layouts, let i = s.layouts.firstIndex(where: { $0.id == id }) else { return .noSuchLayout }
        let name = PaneLayoutStore.cleanName(raw)
        s.layouts[i].name = name
        autosave(s)
        if id == layout.id {
            var l = layout
            l.name = name
            adopt(l)
        } else if id == parked?.id {
            parked?.name = name   // #1538: the parked layout comes back under its new name
        }
        return nil
    }

    /// #901 B3 step 4b (8.1): a Layouts row's Rename opens its inline field. Gate off, or an id the store does not hold:
    /// nothing opens. Main actor (a menu entry's run).
    func beginLayoutRename(_ id: UUID) {
        guard AgentPaneLayout.splitsEnabled, layouts?.layouts.contains(where: { $0.id == id }) == true else { return }
        layoutRenaming = id
    }

    /// The inline field's end, once: `text` nil (Escape, the focus left) writes nothing; Return renames through
    /// renameLayout (the D1 cleaning there, one write, none when unchanged). Another row's late end changes nothing.
    func endLayoutRename(_ id: UUID, _ text: String?) {
        guard layoutRenaming == id else { return }
        layoutRenaming = nil
        if let text { renameLayout(id, to: text) }
    }

    /// #901 B3 step 2 (8.1, 11.2): a switch to layout `id` (step 3 routes the keys, step 4 the rows). Refused as a value
    /// before anything is read or written with the split gate off (.layoutsOff); .noSuchLayout with no store loaded, the
    /// window closed or an id the store does not hold. The active layout: nothing changes, nothing is written. Else the
    /// store from `activate` (the MRU updated) is written once, explicitly, so a switch while the island is off is saved
    /// and bind(store)'s re-adopt keeps it; then the saved layout is adopted with its focus and zoom: syncRuntimes stops
    /// every old runtime before a new one is made, follow() starts the focused pane first; adopt's autosave finds the
    /// store equal. Only the window's pane runtimes: no session is started, resumed, revived or attached (8.1 :619-621).
    /// #901 B3 step 6 (⌘J, 7.4): `pane` of that layout focused in the same write and adopt; zoomed, the zoom moves to it.
    @discardableResult
    func switchLayout(_ id: UUID, focus pane: UUID? = nil) -> PaneRefusal? {
        guard AgentPaneLayout.splitsEnabled else { return .layoutsOff }
        guard !closed, layouts != nil else { return .noSuchLayout }
        // #1538: back from the single-pane view: the layout as it was left (its focus kept), `pane` focused if given;
        // nothing is written (the store still holds it as active).
        if let p = parked, p.id == id {
            parked = nil
            adopt(pane.flatMap { try? p.focus($0).get() } ?? p)
            return nil
        }
        guard id != layout.id else { return nil }
        dragEnded()   // R900-5a-1: the drag's save lands before the store is read
        guard let s = layouts, case let .success(out) = s.activate(id), let saved = out.activeLayout else { return .noSuchLayout }
        let l = pane.flatMap { try? saved.focus($0).get() } ?? saved
        autosave(l == saved ? out : out.storing(l) ?? out)
        parked = nil
        adopt(l)
        return nil
    }

    /// #901 B3 step 6 (section 10 :754-757, 7.1, 7.4): ⌘J. The Needs you rows (the sidebar's order: blocked before done,
    /// newest first) after the focused pane's session, wrapping, the focused one left out; the first blocked one, else
    /// the first done one. Shown in a pane of the active layout: that pane is focused. Else shown in a stored layout (the
    /// first in the stored order, the ⌃N numbers): switchLayout's own path, that pane focused. Else into the focused pane
    /// (7.1 rule 2: a row's click). Zoomed, the zoom moves with the focus (PaneLayout.focus). False, nothing read: the
    /// gate off or the window closed; false, nothing changed: no other session needs you. Never a session verb: only the
    /// window's pane runtimes stop and start. Main actor (the window's key route).
    /// R901-s6-q1: a refused stored-layout switch moves no keys and falls through to the focused pane (rule 2).
    /// #1895 (supervisor ruling, round 3): rule 2 is a pick like a sidebar click, so on a made layout (layoutMade) it follows
    /// rule 1: a session in none of its panes opens the single-pane view (the layout parked, nothing saved); an empty
    /// focused pane takes it (select's empty-pane rule).
    /// `switching` (tests): the switch, nil = switchLayout(_:focus:); no refusal is reachable through the model's own store.
    /// #1862 n180: under keepingKeys (an agent's jump) the fall-through into the focused pane is refused (false, nothing
    /// changed): its retarget swaps the pane's terminal view and AgentTerminalHostSlot.hold hands the new one the keys.
    @discardableResult
    func nextNeedsYou(switching: ((UUID, UUID) -> PaneRefusal?)? = nil) -> Bool {
        guard AgentPaneLayout.splitsEnabled, !closed, let next = nextNeedingYou() else { return false }
        let t = target(next)
        func shown(_ l: PaneLayout) -> UUID? { l.panes.first { $0.target == t }?.id }   // a session, never a History pane
        // #2811: a block can sit in a folded section (Needs you never folds): its section opens as on a header click,
        // before the select, so the list scrolls to a drawn row. Not on an agent's jump: its undo puts no fold back.
        if !keysStay, let s = sections.first(where: { $0.rows.contains { $0.id == next } }), isCollapsed(s.id) { setCollapsed(s.id, false) }
        if let p = shown(layout) {
            focusPane(p)
            attachShown()   // #3178: a remote one that is not attached there, as a click on it; attached: nothing more
        } else if let other = layouts?.layouts.first(where: { $0.id != layout.id && shown($0) != nil }), let p = shown(other),
                  (switching ?? { self.switchLayout($0, focus: $1) })(other.id, p) == nil {
            // The keys move only once switched; adopt's own focusSelection ran only if they were the pane's already.
            if keyFocus != .pane { keyFocus = .pane; focusSelection() }
            attachShown()   // #3178
        } else {
            guard !(keysStay && wouldRetargetFocusedPane(next)) else { return false }
            keyFocus = .pane
            select(next)
            focusSelection()
        }
        return true
    }

    /// #3178: the person's Return on the focused pane's remote session that is shown but not attached (its Attach card), and
    /// their ⌘J to one in a pane: its one attach, and the keys go into it. False, nothing done: anything else is shown, it is
    /// attached, the form or a name field has the keys, or an agent asks (keysStay). The confirm card takes its Return
    /// before any route (AgentsNSWindow.takesConfirmKey); under the form nothing is held (follow lets it go).
    @discardableResult
    func attachShown() -> Bool {
        guard !keysStay, !typingName, let r = focusedRemote,
              terminal.held == AgentTerminalSpawn.remoteKey(host: r.host, name: r.name) else { return false }
        terminal.attachHeld()
        focusSelection()
        return true
    }

    /// ⌘J's pick (nextNeedsYou's): the Needs you rows after the focused pane's session, wrapping, the first blocked one,
    /// else the first done one; nil: no other live session needs you. Reads only.
    /// #2790: a block under its agent counts by its own state, in whatever section its agent is.
    /// #3178: `agent`: an agent's jump asks (nil: as keysStay says).
    func nextNeedingYou(agent: Bool? = nil) -> AgentSidebar.RowID? {
        let rows = sections.flatMap { s in
            s.rows.filter { r in r.block == nil ? s.id == AgentSidebar.needsYouTitle : r.needsYou }
        }
        let mine = layout.panes.first { $0.id == layout.focused }?.target
        let after = rows.firstIndex { target($0.id) == mine }.map { Array(rows[($0 + 1)...] + rows[..<$0]) } ?? rows
        // #3172: a remote one too: the person's ⌘J attaches it as a click does, also where it stands in a pane unattached.
        // #3178: an agent's jump puts none into a pane and attaches none: one that no pane of any layout shows is left out
        // there, so the next session that can be shown is found.
        let all = [layout] + (layouts?.layouts.filter { $0.id != layout.id } ?? [])
        let open = agent ?? keysStay ? after.filter { r in
            r.remote == nil || all.contains { $0.panes.contains { $0.target == target(r.id) } }
        } : after
        return (open.first { $0.state == .blocked } ?? open.first)?.id
    }

    /// #1862 n180 (#1864 reuses it for sessions.focus): `select(id)` would put another target into the focused pane (the
    /// browse rule's answer, `showing`), so its terminal view is swapped and takes the keys the old one had. An agent path
    /// (keepingKeys) skips such a select. A refused show retargets nothing: false.
    /// shortcut: reads the browse rule; a made layout's pick (lockedShowing) parks it for a single-pane view
    /// instead, which this counts as a retarget too (the conservative answer), upgrade if an agent path must pick there.
    func wouldRetargetFocusedPane(_ id: AgentSidebar.RowID) -> Bool {
        guard case let .success(l) = showing(id) else { return false }
        func shownIn(_ p: PaneLayout) -> PaneTarget? { p.panes.first { $0.id == layout.focused }?.target }
        return shownIn(l) != shownIn(layout)
    }

    /// 8.1: the layout numbered `n`, 1 to 9 in the list's order. `n` is outside data (a key): compared, never trapped on;
    /// a number with no layout is a no-op (.noSuchLayout): nothing made, switched or written.
    @discardableResult
    func switchLayout(number n: Int) -> PaneRefusal? {
        guard AgentPaneLayout.splitsEnabled else { return .layoutsOff }
        guard !closed, let s = layouts, n >= 1, n <= s.layouts.count else { return .noSuchLayout }
        return switchLayout(s.layouts[n - 1].id)
    }

    /// #901 B3 step 4a (8.1): one row of the sidebar's Layouts section. `name` is as drawn: the set name, else the
    /// automatic name of its panes' titles, through OutsideText.shown (outside data: never an id or a format string).
    struct LayoutRow: Identifiable, Equatable {
        let id: UUID
        /// 1...9, the stored order (the ⌃N key).
        let number: Int
        let name: String
        let active: Bool
        /// #901 B3 step 5 (section 10): blocked sessions in this layout's panes, an inactive layout only; 0 draws nothing.
        var blocked = 0
        /// #1661: any session in this layout's panes is working (the row draws the working mark, else idle). In `==`, so a flip redraws.
        var working = false
    }

    /// #901 B3 step 5 (section 10): what a session in a pane asks of the person: blocked outranks done (the sidebar's order).
    enum PaneNeed: Equatable { case blocked, done }

    /// Section 10's map: the active layout's panes whose session needs you, and per INACTIVE layout the count of its
    /// distinct blocked sessions (no entry for 0). Pure value.
    struct Attention: Equatable {
        var panes: [UUID: PaneNeed] = [:]
        var layouts: [UUID: Int] = [:]
    }

    /// Needs-you sessions by key, as of the last visible refresh (refresh(sessions:)); nil with the gate off or before
    /// the first visible refresh. Written only when it changes, so an equal refresh publishes nothing.
    @Published private(set) var needs: [AgentSessionKey: PaneNeed]?

    /// #1661: the working sessions' keys, from the same visible refresh as `needs` and written only when they change; nil
    /// with the gate off or before the first visible refresh (every Layouts row idle).
    @Published private(set) var working: Set<AgentSessionKey>?

    static func needing(_ sessions: [AgentSession], remote: [AgentSidebar.Remote] = []) -> [AgentSessionKey: PaneNeed] {
        var out: [AgentSessionKey: PaneNeed] = [:]
        for s in sessions where AgentSidebar.needsYou(s) { out[s.key] = s.state == .blocked ? .blocked : .done }
        for r in remote where r.needsYou { out[AgentSidebar.key(r)] = r.state == .blocked ? .blocked : .done }   // #3172, #3191
        return out
    }

    /// #3172: a pane target's key in `needs` and `working`; nil for a History, browser or empty pane.
    static func liveKey(_ t: PaneTarget?) -> AgentSessionKey? {
        switch t {
        case let .session(d, n)?: AgentSessionKey(dir: d, name: n)
        case let .remote(h, n)?: AgentSessionKey(dir: "@" + h, name: n)
        case .history?, .web?, nil: nil
        }
    }

    /// The map from `needs`, the active layout as it is now and the stored layouts: a pure read; nil with the gate off.
    var attention: Attention? {
        guard AgentPaneLayout.splitsEnabled, let n = needs else { return nil }
        return Self.attention(n, active: layout, stored: layouts?.layouts ?? [])
    }

    static func attention(_ needs: [AgentSessionKey: PaneNeed], active: PaneLayout, stored: [PaneLayout]) -> Attention {
        var a = Attention()
        for p in active.panes { if let k = liveKey(p.target), let v = needs[k] { a.panes[p.id] = v } }
        for l in stored where l.id != active.id {
            let blocked = Set(l.panes.compactMap { liveKey($0.target) }.filter { needs[$0] == .blocked })
            if !blocked.isEmpty { a.layouts[l.id] = blocked.count }
        }
        return a
    }

    /// Section 10's marks of pane `id`: nil for the focused pane (it never shows them) and for one that needs nothing.
    func paneNeed(_ id: UUID) -> PaneNeed? {
        guard id != layout.focused else { return nil }
        return attention?.panes[id]
    }

    /// #901 B3 step 4a (8.1 :625-627): the Layouts section's rows in the stored order; nil: the section is not built.
    /// Gate off: nil before anything is read (nothing drawn, routed or read aloud). Shown when the active layout has two or
    /// more panes or there are two or more layouts. A pure read of the state a user action changes (`layout`, `layouts`,
    /// `sections` for the titles): a refresh that changes none of them gives the same rows.
    var layoutRows: [LayoutRow]? {
        guard AgentPaneLayout.splitsEnabled, let s = layouts, (parked ?? layout).panes.count >= 2 || s.layouts.count >= 2
                || Self.keepsPages(parked ?? layout)
        else { return nil }
        let counts = attention?.layouts ?? [:]   // step 5: inactive layouts only (the map skips the active one)
        let busy = working ?? []
        return s.layouts.prefix(PaneLayoutStore.maxLayouts).enumerated().map { i, stored in
            let l = stored.id == layout.id ? layout : stored   // the active one as it is now (island off too)
            let name = l.name ?? PaneLayoutStore.automaticName(l.panes.map { layoutTitle($0.target) })
            // #1661: any pane's session working (#3172: a remote one too); an empty pane, a gone session or history: idle
            let working = l.panes.contains { p in Self.liveKey(p.target).map(busy.contains) ?? false }
            return LayoutRow(id: l.id, number: i + 1, name: OutsideText.shown(name), active: l.id == layout.id,
                             blocked: counts[l.id] ?? 0, working: working)
        }
    }

    /// A pane's title for an automatic layout name: the sidebar row's title; a gone target the pane's own word for it
    /// (AgentPaneArea.title: its name); no target "Empty".
    private func layoutTitle(_ t: PaneTarget?) -> String {
        switch t {
        case let .session(d, n)?: row(.live(AgentSessionKey(dir: d, name: n)))?.title ?? n
        case let .history(d, id, _)?: row(.history(AgentSessionKey(dir: d, name: id)))?.title ?? id
        case let .remote(h, n)?: row(.remote(host: h, name: n))?.title ?? n   // #3282
        case let .web(d, n)?: webTitle(AgentSessionKey(dir: d, name: n))
        case nil: "Empty"
        }
    }

    /// #2848: the session whose browser pane `pane` is; nil for any other pane.
    func webOwner(_ pane: UUID) -> AgentSessionKey? { layout.panes.first { $0.id == pane }?.target?.webOwner }

    /// #2848: a browser pane's title: its session's as the sidebar shows it now (so a rename is followed), else its name.
    func webTitle(_ key: AgentSessionKey) -> String { "\(row(.live(key))?.title ?? key.name) browser" }

    /// #2791: the browser pane's session is not listed any more. The island off: not known, so no.
    func webEnded(_ key: AgentSessionKey) -> Bool { store.map { s in !s.sessions.contains { $0.key == key } } ?? false }

    /// 8.1 ⌃Tab: the MRU pair, the layout active before this one. One layout: a no-op (.noSuchLayout), nothing written.
    @discardableResult
    func previousLayout() -> PaneRefusal? {
        guard AgentPaneLayout.splitsEnabled else { return .layoutsOff }
        guard !closed, let p = layouts?.previous else { return .noSuchLayout }
        return switchLayout(p)
    }

    /// #901 B3 step 2 (decision c): with the island off, the active layout as the person left it: the pane bind(nil)
    /// emptied (memory only, not their change) is saved with its target. nil, so skipped as before: the gate off, or
    /// nothing recorded, or a target the tree refuses back.
    private func islandOffLayout() -> PaneLayout? {
        guard AgentPaneLayout.splitsEnabled, let e = offEmptied else { return nil }
        guard e.layout == layout.id, layout.panes.contains(where: { $0.id == e.pane && $0.target == nil }) else { return layout }
        return try? layout.replace(e.pane, target: e.target).get()
    }

    /// 8.1: a change of the active layout (or `next`, a whole store) is written once; a call that changes nothing
    /// writes nothing. Runs on the main actor (the layout's didSet, deleteLayout). Causes of the early returns: no
    /// store loaded (`layoutDefaults` nil), the window closed; for a layout change also the island off (`store` nil:
    /// bind(nil) empties the pane, which is not the user's change; the blob keeps their target), the 9-layout cap
    /// (`storing` nil); and no change.
    /// shortcut: one write per committed change, not coalesced per run-loop turn (8.1); B2's divider (save at drag end)
    /// and B3's chained verbs are where coalescing pays.
    /// #1895: every change of a layout is saved at once; the single-pane view (`parked`) is never a layout, never saved.
    private func autosave(_ next: PaneLayoutStore? = nil) {
        guard let d = layoutDefaults, !closed, let s = layouts else { return }
        if next == nil, parked != nil { return }   // #1538: the parked layout stays as saved under the single-pane view
        guard let n = next ?? (store == nil ? islandOffLayout().flatMap(s.storing) : s.storing(layout)), n != s else { return }
        layouts = n
        layoutWrites += 1
        Preferences.setAgentWindowLayouts(n, in: d)
        if let webPaneGone { s.webOwners.subtracting(n.webOwners).forEach(webPaneGone) }   // #2848
    }

    /// Follows `store` (nil: the island is off). Called on open and whenever the
    /// island rebuilds its store. The sidebar fills once the window is visible.
    func bind(_ store: AgentIslandStore?) {
        guard !closed else { return }
        dragEnded()   // R900-5a-1: saved while the old store is still bound (bind(nil) makes autosave a no-op)
        self.store = store
        hasStore = store != nil
        subscription = nil
        guard let store else {
            closeMap()   // #2905: its list came from the island
            letGoOfCleanup()   // #2965: and its folders
            remotes.unwant(.window)   // #1555: the island off lists no remote rows either way
            // QA #713 INFO-4: the island's runner drops every answer once its store is gone.
            if let k = newSession?.starting {
                // R2 F5: answered and waiting for its row: it started, so the form goes; else no answer will come.
                if pendingSpawn?.key == k { newSession = nil } else {
                    newSession?.starting = nil
                    newSession?.status = "No answer for \(k.name): Agent Island is off"
                }
                follow()   // #2058: the started pane goes either way

            }
            pendingSpawn = nil   // #1096 1b: the island back later would expire it over a session that runs
            unseenStarts = []
            claimed = [:]
            sections = []
            // #901 B3 step 2 (decision c): the pane about to be emptied and its target, once per island-off spell.
            if offEmptied == nil, AgentPaneLayout.splitsEnabled {
                offEmptied = (layout.id, layout.focused, layout.panes.first { $0.id == layout.focused }?.target)
            }
            select(nil, manual: false)
            return
        }
        // R1194-2: the island back: the saved layout again (bind(nil) emptied its pane in memory only), before the first
        // refresh, so no first-row pick lands over the saved target and the autosave finds the store equal (no write).
        if let saved = layouts?.activeLayout, saved != layout { parked = nil; adopt(saved) }
        offEmptied = nil
        // @Published sends on willSet with the new value, so the values are used as given.
        subscription = store.$sessions.combineLatest(store.$history, store.$sort, store.$sessionGroups)
            .combineLatest(store.$details, store.$actions)
            .sink { [weak self] v, details, actions in
                MainActor.assumeIsolated {
                    self?.seeSpawn(v.0)
                    self?.refresh(sessions: v.0, history: v.1, sort: v.2, groups: v.3, details: details, actions: actions)
                    self?.pollRemote()
                    self?.feedPty(v.0)   // #896: after the refresh, so a terminal it just attached gets its row
                    self?.stampLastLive(v.0)   // after the refresh: a pane it just filled is stamped by this publish
                }
            }
    }

    /// #831 A2 (4.1a, entry 898 item a): a store publish stamps the shown panes whose session it lists live, at the
    /// publish's own time: the store has no poll time, and this sink runs as it publishes. The age tick never stamps
    /// (its values are the last publish's, so its clock would date a sight it never made); nor does a hidden window.
    private func stampLastLive(_ sessions: [AgentSession]) {
        guard visible, !closed else { return }
        // B1 step 2 (R899-3): every shown pane, from frames (the split gate off: the focused pane alone, 15.0).
        // #900 N900-d: with the gate on, every pane of the active layout (zoomed away and too-small hidden ones keep a
        // runtime, so a stale sight would bind them to an earlier instance's record).
        let stamped = AgentPaneLayout.splitsEnabled ? Set(layout.order) : shownPanes
        lastLive = AgentPaneLayout.stamp(lastLive, layout: layout.id, panes: layout.panes, visible: stamped,
                                         sessions: sessions, at: now())
        stampFar(fresh: true)   // #3289: a pane that took a listed session of another Mac since that list came
    }

    /// #3289: a shown pane's session of another Mac, seen in its list now.
    private func stampFar(fresh: Bool) {
        guard visible, !closed else { return }
        let next = AgentPaneLayout.stampFar(lastLive, layout: layout.id, panes: layout.panes,
                                            visible: AgentPaneLayout.splitsEnabled ? Set(layout.order) : shownPanes,
                                            sessions: remoteSessions, at: now(), fresh: fresh)
        if next != lastLive { lastLive = next }
    }

    /// #3289: a list or History of the other Macs came. What a Resume, Pin or Remove said goes with its record; so does
    /// what a pin of the live session left, once History says it itself.
    private func farListCame() {
        stampFar(fresh: false)
        let ids = Set(remoteHistory.map(\.record.id))
        let kept = remoteResumeText.filter { ids.contains($0.key) || $0.value == AgentIsland.resumingText }
        if kept.count != remoteResumeText.count { remoteResumeText = kept }
        if let store, store.livePins.keys.contains(where: { Self.isFar($0) && ids.contains($0) }) {
            store.livePins = store.livePins.filter { !(Self.isFar($0.key) && ids.contains($0.key)) }
        }
    }

    /// 3.5, phase A: the RAW mapping of a pane target to its sidebar row, never through resolve. A remote pane has none.
    /// #2848: nor has a browser pane.
    nonisolated static func rowID(_ t: PaneTarget?) -> AgentSidebar.RowID? {
        switch t {
        case let .session(dir, name)?: .live(AgentSessionKey(dir: dir, name: name))
        case let .history(dir, id, _)?: .history(AgentSessionKey(dir: dir, name: id))
        case let .remote(h, n)?: .remote(host: h, name: n)
        case .web?, nil: nil
        }
    }

    /// The pane target of a sidebar row; a History row's carries the record's lastSeen as `seen` (3.1).
    private func target(_ id: AgentSidebar.RowID) -> PaneTarget {
        switch id {
        case let .live(k): .session(dir: k.dir, name: k.name)
        case let .history(k): .history(dir: k.dir, id: k.name, seen: row(id)?.record?.lastSeen)
        case let .remote(h, n): .remote(host: h, name: n)
        }
    }

    /// Rebuilds the sidebar from the store's current values (the age clock's tick).
    func refresh() {
        guard let s = store else { return }
        refresh(sessions: s.sessions, history: s.history, sort: s.sort, groups: s.sessionGroups, details: s.details,
                actions: s.actions)
        pollRemote()
    }

    /// #836 (a), #3284: with each refresh (a store publish, the age tick, showing the window) this window says again that it
    /// wants the list, and what is due starts. Hidden, closed or the island off: it does not.
    func pollRemote() {
        guard visible, !closed, store != nil else { return }
        remotes.want(.window)
    }

    /// An answer of the call by hand (tests).
    func remoteListed(_ data: Data?, history: Data? = nil, listed: Bool = false) {
        remotes.remoteListed(data, history: history, listed: listed)
    }

    /// #3295: the entry of `host` for a link clicked in this window; none once it is hidden or closed, whoever else wants the list.
    func remoteHostNow(_ host: String) -> AgentRemoteList.Host? { visible && !closed ? remotes.remoteHostNow(host) : nil }

    /// #3346: `remoteHostNow` has none because this window is out of sight (hidden, minimized or covered), and showing it
    /// wants the list again. Not once it is closed for good, which a new window does not undo, nor with the island off.
    var remoteHostsHidden: Bool { !visible && !closed && store != nil }

    /// #1634: a remote Start waits for its row, or #3296 a notice does.
    var awaitsRemoteRow: Bool {
        pendingSpawn.map { AgentTerminalSpawn.remoteHost($0.key) != nil } ?? false
            || pendingResume.map { $0.answered && Self.isFar($0.key) } ?? false   // #3289
            || unseenStarts.contains { AgentTerminalSpawn.remoteHost($0.key) != nil } || awaitedRow != nil
    }

    /// #3284: a list of the other Macs changed; new times alone ask for no build here (`SidebarInputs`).
    func remoteSessionsChanged(_ change: AgentRemoteList.Change) {
        if change == .content { XrayFarTodos.shared.listed(remotes.remoteSessions, hosts: remotes.remoteHosts) }   // #3288
        guard let s = store else { return }
        farListCame()   // #3289: before the refresh, which reads the sights and the words
        refresh(sessions: s.sessions, history: s.history, sort: s.sort, groups: s.sessionGroups, details: s.details,
                actions: s.actions)
        landAwaitedRow()   // after the refresh: the row is in the sidebar
    }

    /// #3296: the row of another Mac a click on its notice waits for: that Mac's list comes a moment after the notice.
    /// Dropped, with no word, when the person goes on: a pick, another pane or layout, a mouse-down in the sidebar, a key
    /// typed, a new session or shell, a change in the open form, the window closed. A covered window or another app in
    /// front drops nothing, nor does an agent's sessions.focus (keysStay).
    private(set) var awaitedRow: (id: AgentSidebar.RowID, form: AgentNewSessionForm?, turn: Int)?
    private var awaitedTurn = 0
    static let awaitRowFor: TimeInterval = 8

    func dropAwaitedRow() { awaitedRow = nil }

    /// #3296: `click` on the row of session `name` of `host`, now or as soon as it is listed; `never` when it is not in time.
    /// The same row again keeps the wait under way; another one replaces it.
    func clickWhenListed(host: String, name: String, never: @escaping @MainActor () -> Void) {
        let id = AgentSidebar.RowID.remote(host: host, name: name)
        if remoteLists(id) { return click(id) }
        if let a = awaitedRow, a.id == id, a.form == newSession { return }
        awaitedTurn += 1
        let turn = awaitedTurn
        awaitedRow = (id, newSession, turn)
        remoteAfter(Self.awaitRowFor) { [weak self] in
            guard let self, let a = self.awaitedRow, a.turn == turn else { return }
            self.awaitedRow = nil
            if a.form == self.newSession { never() }
        }
        guard remotes.remoteFollows != true else { return }   // the follow child says it by itself
        remotes.askAgain()
        pollRemote()
    }

    private func landAwaitedRow() {
        guard let a = awaitedRow, remoteLists(a.id) else { return }
        awaitedRow = nil
        if a.form == newSession { click(a.id) }
    }

    func remoteLists(_ id: AgentSidebar.RowID) -> Bool {
        remotes.remoteLists(id)
    }

    /// #836: the focused pane's remote session while its row is listed; nil for anything else.
    var focusedRemote: AgentSidebar.Remote? {
        guard case let .remote(h, n)? = focusedTarget else { return nil }
        return row(.remote(host: h, name: n))?.remote
    }

    private func refresh(sessions: [AgentSession], history: [DchHistoryRecord], sort: AgentIslandSort,
                         groups: [SessionGroup], details: AgentIslandRowDetails, actions: [AgentSessionKey: String]) {
        // Hidden or closed: nothing is rebuilt; showing again reads the store afresh.
        guard visible, !closed else { return }
        let perfOp = Perf.begin("sidebar.refresh")   // #2359: measurement only
        defer { Perf.end("sidebar.refresh", perfOp) }
        // #2451: the steps are their own floored ops, sidebar.refresh.<step>, so a slow refresh names its step in the field.
        var cur: (name: StaticString, op: PerfOp)?
        func step(_ name: StaticString?) {
            if let c = cur { Perf.end(c.name, c.op) }
            cur = name.map { ($0, Perf.begin($0)) }
        }
        defer { step(nil) }
        step("sidebar.refresh.build")
        refreshes += 1
        farActions.took(remotes.remoteSessions)   // #3283: before anything below reads them
        farGroupEdits.took(remotes.remoteHosts, remotes.remoteSessions)   // #3344
        dropEndedFarDrafts()
        // #1469: an effort switch's next answer; one that kept another level says so on its row.
        for (key, text) in interaction.effortLanded(sessions, far: remoteSessions) { refusal = AgentWindowRefusal(id: Self.liveRow(key), text: text) }
        // #901 B3 step 5 (section 10): the attention source, on this visible refresh only; gate off: stays nil.
        let n = AgentPaneLayout.splitsEnabled ? Self.needing(sessions, remote: remoteSessions) : nil
        if n != needs { needs = n }
        let w = AgentPaneLayout.splitsEnabled ? Set(sessions.lazy.filter { $0.state == .working }.map(\.key))
            .union(remoteSessions.lazy.filter { $0.state == .working }.map(AgentSidebar.key)) : nil
        if w != working { working = w }
        // #1324: a remote Resume's text by its record id ("@" + host: never a local key).
        // #3283: not `farActions`: a record can have the key its session had, and its words are not the record's.
        let inputs = SidebarInputs(blocks: store?.agentBlocks ?? false, history: history, sort: sort, groups: groups, details: details,
                                   actions: actions.merging(remoteResumeText) { a, _ in a }, remote: remotes.remoteContent,
                                   remoteHosts: remoteHosts, remoteHistory: remoteHistory, hideEmptyGroups: store?.hideEmptyGroups ?? false,
                                   historyQuery: historyQuery, groupTabs: store?.groupTabs ?? true, farActions: farActions.version,
                                   farGroups: farGroupEdits.version, farEdit: groupEdit.flatMap { $0.far == nil ? nil : $0.id })
        let t = now()
        let new: [AgentSidebar.Section]
        // #1634: the same sessions and titles, only activity or the clock moved (#2509: a reorder it made included): the
        // ages are read again, no build;
        // and when no age changed either, nothing publishes (the rows keep their sessions of the last publish: nothing
        // drawn reads a row's activity, only its age and its place). Empty sections: bind(nil) cleared them, so build.
        let reaging = built.map { $0.inputs == inputs && !sections.isEmpty && AgentIsland.onlyActivityMoved(sessions, $0.sessions) } ?? false
        // #2509: the re-age (a reorder re-sorts there now, instead of building) is its own floored step, after the checks.
        if reaging { step("sidebar.refresh.reage") }
        if reaging, let aged = AgentSidebar.reaged(sections, sessions: sessions, remote: remoteSessions, sort: sort, now: t) {
            // #2509: the same ages in the same places, and the same rows in those places (a re-sort can swap two "" ages).
            let same = aged.map(\.rows).map { $0.map(\.age) } == sections.map(\.rows).map { $0.map(\.age) }
                && aged.map(\.rows).map { $0.map(\.id) } == sections.map(\.rows).map { $0.map(\.id) }
            new = same ? sections : aged
        } else {
            sectionBuilds += 1
            new = holdingFarEdit(AgentSidebar.sections(
                sessions: sessions, history: history, sort: sort, groups: groups,
                details: details, now: t, actions: inputs.actions, remote: remoteSessions,
                remoteHosts: remoteHosts, remoteHistory: remoteHistory, hideEmptyGroups: inputs.hideEmptyGroups,
                historyQuery: historyQuery, blocks: inputs.blocks, groupTabs: inputs.groupTabs, farActions: farActions.words))
        }
        built = (sessions, inputs)
        if let map { map.update(mapRows()); lookAtRoutes() }   // #2905: only while it is open
        publishing = (sessions, history)
        defer { publishing = nil }
        if new != sections { sections = new }
        dropGoneFarEdit()   // #3344
        if let c = store?.groupColors, c != groupColors { groupColors = c }   // #2061: a ≤8-entry compare
        // #831 B1 (4.3): the focused pane re-resolved on every publish. A session that ended stays Ended (4.4) and
        // swaps once to its own record (4.5: G2 subsumed). #1929: a removed record's panes close (the only pane goes
        // empty) before the resolve, so the selection is never another record.
        if let id = removing, row(.history(id)) == nil {
            removing = nil
            for p in removingPanes where layout.panes.contains(p) {
                if layout.panes.count > 1 { closePane(p.id) } else { select(nil, manual: false) }
            }
            removingPanes = []
        }
        closeEndedShells(sessions, history)   // #3642: before the resolve too
        step("sidebar.refresh.settle")
        settle()
        step("sidebar.refresh.follow")
        follow()
        step("sidebar.refresh.land")
        if confirming != nil, confirmingSession == nil, confirmingRecord == nil, confirmingFar == nil { confirming = nil }
        if let k = renaming, !sessions.contains(where: { $0.key == k }), farNow(k) == nil { renameEdit = nil }   // it ended: no field
        // #853 F1 (QA #699): a busy Return's refusal goes with the running text it was refused under,
        // so the row's outcome ("Restarted", a failure, the Stop's result) shows. Other refusals keep theirs.
        if let r = refusal, r.text == AgentIsland.renameBusyText, case .live(let k) = r.id,
           AgentWindowControls.lock(actions[k]) == nil { refusal = nil }
        // #948 F2, F3: before landSpawn, so no check here runs on this publish's values after a write it made.
        expireDirLine(sessions: sessions, actions: actions)
        endUnlisted(history)
        landSpawn()   // #847
        landUnseen()   // #2852
        landResume()   // #1924
        // #828: the first shown row; every section folded leaves the hint, not a hidden pick.
        if !filled, !rows.isEmpty {
            filled = true
            // B1 step 2: only into an empty focused pane; a pane with a target (an adopted layout's, its session gone)
            // keeps it and shows its placeholder (R3.4), never another conversation.
            // #836: never a remote row: an attach there takes the session from the device that has it (dch exit 5).
            if focusedTarget == nil, let first = navigableIDs.first(where: { if case .remote = $0 { false } else { true } }) {
                select(first, manual: false)
            }
        }
    }

    var rows: [AgentSidebar.Row] { sections.flatMap(\.rows) }
    func row(_ id: AgentSidebar.RowID) -> AgentSidebar.Row? { rows.first { $0.id == id } }
    /// The focused pane's row: its Ended session's last live row (4.4), else the selection's row.
    var selectedRow: AgentSidebar.Row? { ended?.row ?? selection.flatMap { row($0) } }
    /// #831 B1 (4.4): the focused pane is Ended (kept blocks, display only: nothing opens, sends or asks on it).
    var focusedEnded: Bool { ended != nil }

    var focusedTarget: PaneTarget? { layout.panes.first { $0.id == layout.focused }?.target }

    /// 4.1 on the focused pane, against the publish being handled, else the store as it is now. No store: nil.
    private func focusedContent() -> PaneContent? { resolvedContent(of: layout.focused, focusedTarget) }

    /// 4.1 on one pane of the active layout (its own slot of the lastLive map). No store or no target: nil.
    private func resolvedContent(of pane: UUID, _ target: PaneTarget?) -> PaneContent? {
        guard let t = target,
              let v = publishing ?? store.map({ (sessions: $0.sessions, history: $0.history) }) else { return nil }
        // #1324: a remote History pane resolves to its record while dch lists it.
        // #3289: a session's pane takes its record from an answer of now only.
        var far = remoteHistory, listed = false
        if case let .remote(h, n) = t { far = far.filter { !$0.stale }; listed = remoteLists(.remote(host: h, name: n)) }
        return AgentPaneLayout.resolve(t, sessions: v.sessions, history: v.history + far.map(\.record),
                                       lastLive: lastLive[AgentPaneLayout.PaneSlot(layout: layout.id, pane: pane)], farListed: listed)
    }

    /// 4.3: the focused pane resolved now; its session only when `.live` (an ended, removed or empty pane: nil).
    var focusedLive: AgentSession? {
        guard !closed, case .live(let s)? = focusedContent() else { return nil }
        return s
    }

    /// 3.5 (B1): a content's sidebar row.
    nonisolated static func resolvedRow(_ c: PaneContent?) -> AgentSidebar.RowID? {
        switch c {
        case let .live(s)?: .live(s.key)
        case let .history(r)?: .history(r.id)
        case .notRunning?, .removed?, .web?, nil: nil
        }
    }

    /// #831 B1: re-resolves the focused pane and writes `content`, `ended` and `selection`. Ended (M1) is entered only
    /// on a `.live` -> `.notRunning` edge of the same target while the transcript runs (visible): a session that
    /// ended while hidden had its blocks freed, so it shows nothing kept. Any other content or target drops the kept
    /// blocks (`drop()`), so a name reuse never runs `start()` on them (4.4 (b)). No store: the raw mapping (3.5 A).
    /// B1 step 2: every pane of the active layout is settled (its own content and Ended state); `selection` stays the
    /// focused pane's.
    /// True when it published (a change of row, or of focusedEnded).
    @discardableResult
    private func settle() -> Bool {
        defer { syncRowFlags() }   // #2094: after the row is written, so a flag never runs ahead of `selection`
        let wasEnded = focusedEnded
        for p in layout.panes { if let r = runtimes[p.id] { settle(r, target: p.target) } }
        // #836: a remote pane resolves to no content (AgentPaneLayout.resolve); its row is the selection while listed.
        let s = store == nil ? Self.rowID(focusedTarget) : focusedRemote.map { AgentSidebar.RowID.remote(host: $0.host, name: $0.name) }
            ?? Self.resolvedRow(content)
        // Any change of row drops the confirm strip's question, a refusal and the rename field (R5), as a
        // `select()` did before B1 for the publish-driven changes too (an end, the swap to History).
        if s != selection {
            selection = s
            confirming = nil
            refusal = nil
            renameEdit = nil
        } else if focusedEnded != wasEnded {
            objectWillChange.send()   // the view reads focusedEnded: told even when the row stays (an emptied pane)
        } else {
            return false
        }
        return true
    }

    /// One pane's runtime. Ended entry: a `.live` -> `.notRunning` edge of the same target while this pane's
    /// transcript runs (shown, visible window); exit: any other content or target (`drop()`).
    private func settle(_ r: AgentPaneRuntime, target t: PaneTarget?) {
        let was = r.content
        let c = store == nil ? nil : resolvedContent(of: r.pane, t)
        if case .live(let s)? = c { r.liveRow = row(.live(s.key)) }
        var relisted = false
        if case let .remote(h, n)? = t, remoteLists(.remote(host: h, name: n)) {
            r.liveRow = row(.remote(host: h, name: n))
            relisted = true
        }
        // #900 N900-e (4.4): a suspended pane (zoomed away, too-small hidden: gate on only) keeps its blocks: Ended too.
        if case .notRunning? = c, case .live? = was, !relisted, r.ended == nil, visible,
           r.transcript.running || r.transcript.suspended,
           let t, let kept = r.liveRow, kept.id == Self.rowID(t) {
            r.ended = (t, kept)
        } else if r.ended == nil, visible, case .notRunning? = c, let t, let kept = farPicture(r, t) {
            r.ended = (t, kept)
        } else if let e = r.ended {
            var stays = false
            if case .notRunning? = c { stays = e.target == t && !relisted }
            if !stays {
                r.ended = nil
                r.transcript.drop()   // the one swap, a name reuse, a retarget: the kept model goes (4.4 (b), (e))
            }
        }
        if r.content != c { r.content = c }   // published only on a change (one view update per change)
    }

    /// #3308: the row of another Mac's session that ended, when pane `r` still holds its last picture (made final here). Ended:
    /// its Mac answers and does not list it; where the list does not say who answers, the client ended without an error.
    private func farPicture(_ r: AgentPaneRuntime, _ t: PaneTarget) -> AgentSidebar.Row? {
        guard case let .remote(h, n) = t, var kept = r.liveRow, kept.id == Self.rowID(t), !remoteLists(kept.id),
              let term = r.terminal, remotes.answers(h) ?? (term.phase == .ended && kept.remote?.stale == false),
              term.keepPicture(of: AgentTerminalSpawn.remoteKey(host: h, name: n)) else { return nil }
        kept.remote?.ended = true
        return kept
    }

    func isCollapsed(_ title: String) -> Bool {
        sidebarMode != .mini && AgentSidebar.folds(title) && collapsed.contains(title)   // #1383: Mini's rail draws no headers, so no fold
    }

    /// Folds or unfolds `title` (a header click); a section that never folds is left alone.
    func setCollapsed(_ title: String, _ on: Bool) {
        guard sidebarMode != .mini, AgentSidebar.folds(title) else { return }   // #1383: Mini never writes Full's fold
        var folds = collapsed
        if on { folds.insert(title) } else { folds.remove(title) }
        // #3191: the names of other Macs' groups are stored, so only so many of them, this one always.
        if on, AgentSidebar.isFarGroup(title) {
            let others = folds.filter { AgentSidebar.isFarGroup($0) && $0 != title }.sorted()
            folds.subtract(others.prefix(max(0, others.count - (Self.maxFarFolds - 1))))
        }
        collapsed = folds
    }
    static let maxFarFolds = 64

    /// #3344: the fold of section `from` goes along to `to`; `keep`: `from` stays too, another Mac has it. False: nothing to do.
    func carryFold(_ from: String, to: String, keep: Bool) -> Bool {
        guard collapsed.contains(from), !collapsed.contains(to) else { return false }
        var folds = collapsed
        if !keep { folds.remove(from) }
        guard folds.filter(AgentSidebar.isFarGroup).count < Self.maxFarFolds else { return false }
        folds.insert(to)
        collapsed = folds
        return true
    }

    func toggleCollapsed(_ title: String) { setCollapsed(title, !isCollapsed(title)) }

    /// Left / right arrows: fold or unfold the selected row's section.
    func collapseSelected(_ on: Bool) {
        guard let sel = selection, let s = sections.first(where: { $0.rows.contains { $0.id == sel } }) else {
            // QA #660 note 1: Right with nothing selected and nothing shown unfolds the first
            // folded section; then (or when rows show) it selects the first shown row.
            if !on, selection == nil {
                if navigableIDs.isEmpty, let s = sections.first(where: { isCollapsed($0.id) && !$0.rows.isEmpty }) { setCollapsed(s.id, false) }   // #2106
                move(1)
            }
            return
        }
        setCollapsed(s.id, on)
    }

    /// The rows up/down walk: the shown ones, plus the selection where it sits when its
    /// section is folded (so a move goes to its neighbour, never into a folded section).
    var navigableIDs: [AgentSidebar.RowID] {
        sections.flatMap { s in isCollapsed(s.id) ? s.rows.filter { $0.id == selection } : s.rows }.map(\.id)
    }

    /// `manual`: the human's pick (a click, a key, a menu); it drops a pending follow-to-History.
    /// Any change of row drops the confirm strip's question (R5).
    /// #847: a manual pick also closes the New session form and drops a pending spawn's selection.
    /// #3178: `arms` false: a step with the keys (move): a remote row is shown, never attached.
    func select(_ id: AgentSidebar.RowID?, manual: Bool = true, arms: Bool = true, placement: PaneLayout.Placement = .focused) {
        let sp = Perf.begin("agents.switch")   // #2077
        defer { Perf.end("agents.switch", sp) }
        // #2500: the steps are their own floored ops, agents.switch.<step>, so a slow switch names its step in the field
        var cur: (name: StaticString, op: PerfOp)?
        func step(_ name: StaticString?) {
            if let c = cur { Perf.end(c.name, c.op) }
            cur = name.map { ($0, Perf.begin($0)) }
        }
        defer { step(nil) }
        step("agents.switch.pick")
        if manual { removing = nil; pendingSpawn = nil; newSession = nil; pendingResume = nil }
        if manual, !keysStay { dropAwaitedRow() }   // #3296
        // #831 A2 (3.5): into the focused pane through the browse rule, never straight into the tree. One pane: the
        // pick replaces its target (or swaps it for the name's own record, #580); B1: `selection` is its resolve, and
        // `settle()` drops the strip's question on a change of row.
        // #1538: a made layout's own pick (the human's, into the focused pane) goes through lockedShowing; #1895: an empty
        // focused pane takes it instead (after Split or "+"); a session the layout shows still only focuses its pane.
        let next = if let id, manual, placement == .focused, layoutMade, focusedTarget != nil { lockedShowing(id) } else {
            id.map { showing($0, placement: placement) } ?? layout.replace(layout.focused, target: nil)
        }
        step("agents.switch.layout")
        switch next {
        case let .success(l):
            if paneRefusal != nil { paneRefusal = nil }
            // #1700: Open to the Side from the single-pane view: a new layout of the view and the side pane
            if placement == .side, parked != nil, l.order != layout.order { unpark(l) } else {
                layout = l
                if placement == .side, parked == nil { autosave() }   // #1826; #1832: never the parked single-pane view
            }
        case let .failure(r):
            paneRefusal = r   // R899-2: kept for the pane notice line, never dropped silently
        }
        // #1330 (R836-q1): only the human's pick (a click, ⌘J) arms a remote attach; follow() alone never starts one, nor
        // does a step through the list (#3178: it would take over each session it passes) or an agent's jump or its undo.
        // #1477 b3: armed after the move, on the pane the pick focused (rule 1 can move the focus to another pane's terminal).
        step("agents.switch.follow")
        if manual, arms, !keysStay, case let .remote(h, n)? = id { terminal.arm(AgentTerminalSpawn.remoteKey(host: h, name: n)) }
        follow(xray: false)
        step("agents.switch.xray")   // #2500: the X-ray drawer's follow (AgentsNSWindow.followXray), follow()'s last act as before
        if !closed { noteXrayShown() }   // follow()'s own rule: a closed window's follow returns before its defer
    }

    /// #845: the selection sits in a folded section (Right unfolds it before it moves in).
    var selectionFolded: Bool {
        sections.first { $0.rows.contains { $0.id == selection } }.map { isCollapsed($0.id) } ?? false
    }

    /// #845: a row click, Return or Right: the keyboard into the selected live session's terminal (once its client
    /// is live; #1471: Terminal is the only mode). False, and the focus
    /// stays where it is: nothing there takes input (History, an ended session's held row, none), or the rename
    /// field is editing. Only the human's actions call it, never a selection the model makes itself.
    @discardableResult
    func focusSelection() -> Bool {
        // #2849: a browser pane has no terminal; the page in front takes the keys, under the same conditions.
        if webOwner(layout.focused) != nil {
            return !keysStay && !typingName && newSession == nil && webKeys?.give() == true
        }
        // #887 (QA #747 INFO-4): the New session form covers the pane, so its session takes no input meanwhile.
        // #1862 n170: inside keepingKeys (an agent's pane change) no terminal takes the keys.
        guard !keysStay, renaming == nil, newSession == nil, !focusedEnded,
              selectedRow?.session != nil || selectedRow?.remote != nil else { return false }
        terminal.focus()   // #1471: Terminal is the only mode
        return true
    }

    /// #1862 n170: true only inside `keepingKeys`.
    private(set) var keysStay = false

    /// #1862 n170: `body` (the control channel's pane changes: window.nextNeedsYou and its undo) shows and focuses panes
    /// as the human's keys do, but the keys stay where they are, as sessions.focus leaves them: focusSelection refuses
    /// meanwhile (every pane focus path asks it) and keyFocus is put back after. The human's ⌘J never runs inside it.
    func keepingKeys<T>(_ body: () throws -> T) rethrows -> T {
        let held = (keyFocus, keysStay), typed = terminalHasKeys
        keysStay = true
        defer {
            (keyFocus, keysStay) = held
            if typed, !terminalHasKeys { webKeys?.terminalWent() }   // #2852
        }
        return try body()
    }

    /// #2852: a terminal of the window has the keyboard, or gets it as soon as it can take it.
    private var terminalHasKeys: Bool {
        allTerminals.contains { t in t.focusPending || t.view.map { $0.window?.firstResponder === $0 } == true }
    }

    /// #2852: a terminal, a page or (#2857) a text field of the window has the person's keyboard, or lost it to an agent (isQuiet).
    var personTypes: Bool { webKeys?.isPages == true || webKeys?.fieldHasKeys == true || terminalHasKeys }

    /// #2849, #2852: an agent's layout change (and its undo) while the person types: a field keeps the keyboard (#2857), no other pane gets
    /// the keyboard. The focused pane after it shows what they type in (the same session in another layout, a refusal that
    /// put the layout back): that one has it again.
    func keepingTypedKeys<T>(_ body: () throws -> T) rethrows -> T {
        guard personTypes else { return try body() }
        let typedIn = webKeys?.isQuiet == true || webKeys?.fieldHasKeys == true ? nil : focusedTarget
        defer { if let typedIn, typedIn == focusedTarget { focusSelection() } }
        return try keepingKeys(body)
    }

    /// #2859: the person types in a field that goes when another layout is shown: a find bar or a rename in a header goes with
    /// its pane, the X-ray drawer turns to another session, a layout's rename ends. The History filter and the group names (the
    /// sidebar's) and the New session form with its prompt (#2857) stay. #2861: nobody types in a window that is hidden or covered.
    var typesInPaneField: Bool {
        guard visible, let typed = webKeys?.typedField, !(typed is AgentComposerTextView), newSession == nil, newGroup == nil,
              groupEdit.map({ $0.kind != .delete }) != true else { return false }
        return (typed.delegate as? NSTextField)?.placeholderString != AgentHistoryFilterField.placeholder
    }

    /// #2861: that field is one of the X-ray drawer, which is the focused pane's: not a name, the find bar or a page's address.
    private var typesInDrawer: Bool {
        guard typesInPaneField, !typingName, XrayPanels.shared.open[layout.focused] != nil, webKeys?.typesAddress != true, webKeys?.typedAsk == nil else { return false }
        return (webKeys?.typedField?.delegate as? NSTextField)?.placeholderString != AgentTerminalFindBar.placeholder
    }

    /// #2861: that field goes as soon as the window's session is another one: a rename in the header (settle) or the drawer's.
    private var fieldFollowsFocus: Bool { typesInPaneField && renaming != nil || typesInDrawer }

    /// #2861: a second pane on screen moves the drawer out of the pane it is in, and its field would go.
    var secondPaneEndsTyping: Bool { typesInDrawer && shownPanes.count == 1 }

    /// #2859: an agent's pick of `id` would take that field away: the focused pane shows another session, or (all that ends a
    /// layout's rename) another layout is shown, by lockedShowing's rule. An empty focused pane takes the pick, no field goes.
    func pickEndsTyping(_ id: AgentSidebar.RowID) -> Bool {
        guard typesInPaneField, let now = focusedTarget else { return false }
        if fieldFollowsFocus { return now != target(id) }
        guard layoutRenaming != nil else { return wouldRetargetFocusedPane(id) }
        let t = target(id)
        return now != t && ((parked ?? layout).pane(showing: t) != nil) == (parked != nil)
    }

    /// #2859: the same for an agent's jump (nextNeedsYou), always to another session: the layout has no pane with it, so another one is shown.
    var jumpEndsTyping: Bool { typesInPaneField && nextNeedingYou(agent: true).map { fieldFollowsFocus || layout.pane(showing: target($0)) == nil } == true }

    /// #1538: a pick on a made layout (select). A session the layout shows: the browse rule on the layout (its pane focused; from the
    /// single-pane view, back to the layout as it was left). Any other: the single-pane view shows it, the layout parked
    /// (set before select's write, so its autosave saves nothing); already there, the view's own pane takes it.
    private func lockedShowing(_ id: AgentSidebar.RowID) -> Result<PaneLayout, PaneRefusal> {
        let t = target(id), home = parked ?? layout
        let area = CGRect(origin: .zero, size: paneArea.size)
        if parked != nil, focusedTarget == t { return .success(layout) }   // #2791: the selected row again moves nowhere
        if home.pane(showing: t) != nil {
            let out = home.show(t, placement: .focused, minimum: paneMinimum, in: area, splitsEnabled: true)
            if case .success = out { parked = nil }
            return out
        }
        if parked != nil { return layout.show(t, placement: .focused, minimum: paneMinimum, in: area, splitsEnabled: true) }
        dragEnded()   // #1895 (R900-5a-1): the drag's save lands before the park (autosave never saves a parked layout)
        parked = layout
        return .success(.single(t))
    }

    /// #900 B2 step 6b1: the browse rule's answer for row `id` (select's own call; the row menu reads it). `.side` splits
    /// in the pane area at the minimum paneFrames tiles with; `.focused` never reads the area.
    func showing(_ id: AgentSidebar.RowID, placement: PaneLayout.Placement = .focused) -> Result<PaneLayout, PaneRefusal> {
        countDryRun()
        return layout.show(target(id), placement: placement, minimum: paneMinimum, in: CGRect(origin: .zero, size: paneArea.size),
                    splitsEnabled: AgentPaneLayout.splitsEnabled)
    }

    /// #1491: the pane title switcher's list for `pane`: the sidebar's rows in its order, History left out, each with the
    /// number (1-based, layout order) of ANOTHER pane that shows its session, nil when none does.
    func switcherRows(for pane: UUID) -> [(row: AgentSidebar.Row, inPane: Int?)] {
        let order = layout.order
        return sections.filter { $0.id != "History" }.flatMap(\.rows).map { r in
            let shown = layout.pane(showing: target(r.id)).flatMap { $0 == pane ? nil : order.firstIndex(of: $0) }
            return (r, shown.map { $0 + 1 })
        }
    }

    /// #1491: a pick in pane `pane`'s title switcher: row `id` goes into THAT pane (focused or not), swapping with a pane
    /// that already shows it (PaneLayout.put), then the pane takes the focus and the keys as a sidebar click does (a remote
    /// row arms its attach). The pane's own session, or a pane no longer in the layout: nothing changes.
    /// #1895: the title switcher's pick, Swap Session… and a centre drop act alike and are saved (autosave).
    /// #2294: `fill`, a centre drop: on an empty pane a session shown elsewhere moves (PaneLayout.fill), never swaps.
    func choose(_ id: AgentSidebar.RowID, into pane: UUID, fill: Bool = false) {
        if parked != nil { select(id); focusSelection(); return }   // #1700: the single-pane view's one pane takes the pick
        let picked = fill ? layout.fill(target(id), in: pane) : layout.put(target(id), in: pane)
        guard case let .success(put) = picked, put != layout,
              case let .success(l) = put.focus(pane) else { return }
        dropAwaitedRow()   // #3296
        removing = nil; pendingSpawn = nil; newSession = nil
        if paneRefusal != nil { paneRefusal = nil }
        layout = l
        if case let .remote(h, n) = id { terminal.arm(AgentTerminalSpawn.remoteKey(host: h, name: n)) }
        follow()
        focusSelection()
    }

    /// #1492: the drop indicator: the pane a sidebar row is dragged over and the zone it would take; nil, none.
    /// #2148: kept in `dragHints`, not published here, so a hover change redraws the hint layers only (not the pane tree).
    var dropHover: (pane: UUID, zone: PaneDropZone)? { dragHints.hover }
    /// #2148: a row's drag from its start to its end (AgentRowDragSourceView) and the zone under it.
    /// #2811: it asks at a drag's start whether the row is a block under its agent, which no group takes.
    private(set) lazy var dragHints: AgentDragHints = {
        let hints = AgentDragHints()
        // #3290: another Mac's session goes to the groups of its own Mac alone, a pane's header with no row listed to none.
        hints.takers = { [weak self] in self?.farTakers($0) }
        hints.refusesGroups = { [weak self] token in
            self?.rows.contains { $0.block != nil && Self.dragToken($0.id) == token } ?? false
        }
        return hints
    }()

    /// #2149: a sidebar section a drag moves a session's group onto: a group's (its fold id) or the plain Sessions
    /// section (no group); nil for any other (Needs you, Other machines, History).
    static func groupDropTarget(_ section: AgentSidebar.Section) -> String? {
        section.id == "Sessions" || AgentSidebar.groupSessions(section) != nil ? section.id : nil
    }
    /// #2149: a folded group unfolds after this long under a drag.
    static let groupUnfoldDelay: TimeInterval = 0.6
    /// #2149 seam: runs the unfold after its delay (tests fire it by hand).
    var groupUnfoldAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
    }
    /// #2149: bumped on each new hovered target, so an older target's unfold timer does nothing.
    private var groupUnfoldTicket = 0

    /// #2149: a drag over sidebar target `section`: it lights (dragHints.group) and, folded, unfolds after
    /// groupUnfoldDelay unless the drag left it or ended first. The same target again changes nothing.
    func groupDropOver(_ section: String) {
        guard dragHints.group != section else { return }
        guard !dragHints.groupless else { return }   // #2811: no light, no unfold
        guard groupTakes(section) else { return }   // #3290
        dragHints.group = section
        groupUnfoldTicket &+= 1
        guard isCollapsed(section) else { return }
        let ticket = groupUnfoldTicket
        groupUnfoldAfter(Self.groupUnfoldDelay) { [weak self] in
            guard let self, self.groupUnfoldTicket == ticket, self.dragHints.active, self.dragHints.group == section else { return }
            self.setCollapsed(section, false)
        }
    }

    /// #2149: the drag left sidebar target `section`: its light goes; another's stays.
    func groupDropExit(_ section: String) {
        if dragHints.group == section { dragHints.group = nil }
    }

    /// #2149: `token` (a row's, or a session pane header's: the same row token) dropped on sidebar target `section`: the
    /// Move to group menu's move for that session, through the same setGroup (a group: that group; Sessions:
    /// Automatic). Only a row the menu offers Move to group for (a live local row on a dch that sets groups), onto a
    /// group the menu enables. Its own group, Sessions for a row already Automatic, an empty pane's token, a History
    /// row or any other text: false, nothing moves. #3290: another Mac's row: farGroupDrop.
    /// The selection and the panes are left as they are.
    @discardableResult
    func groupDrop(_ token: String, onto section: String) -> Bool {
        groupDropExit(section)
        if Self.isRemoteToken(token) { return farGroupDrop(token, onto: section) }   // #3290
        guard !closed, let store, let row = rows.first(where: { Self.dragToken($0.id) == token }), row.host == nil,
              row.block == nil,   // #2811: its place comes from its agent
              let s = row.session, !AgentWindowControls.moveToGroupMenu(s, store: store).isEmpty,
              let target = sections.first(where: { $0.id == section }), Self.groupDropTarget(target) != nil else { return false }
        if AgentSidebar.groupSessions(target) == nil {
            guard !(s.groupManual ?? "").isEmpty else { return false }   // already Automatic: nothing to clear
            setGroup(s, nil, false)
            return true
        }
        guard AgentIsland.passable(target.title),
              SessionGroup.nameKey(s.group ?? "") != SessionGroup.nameKey(target.title) else { return false }
        setGroup(s, target.title, false)
        return true
    }

    /// #1492: a row's drag payload: a live or remote row's id as text; a History row has none (not draggable).
    static func dragToken(_ id: AgentSidebar.RowID) -> String? {
        if case .history = id { return nil }
        return String(describing: id)
    }

    /// #3191: `dragToken` of a remote row: the case's name leads it.
    static func isRemoteToken(_ token: String) -> Bool { token.hasPrefix("remote(") }

    /// #1895 (rule 4): a pane header's drag payload: its session's row token, so a drop on another pane's edge moves the
    /// pane there (PaneLayout.split closes the pane that showed it) and on its centre swaps the two (put); always on, no
    /// mode. A row with no token (History) or the split gate off: nil, no drag.
    /// #1927: an empty pane of several drags too: its own token (emptyPaneToken), never a row's.
    func paneDragToken(_ pane: UUID) -> String? {
        guard AgentPaneLayout.splitsEnabled, let p = layout.panes.first(where: { $0.id == pane }) else { return nil }
        guard let t = p.target else { return layout.panes.count > 1 ? Self.emptyPaneToken(pane) : nil }
        if t.webOwner != nil { return layout.panes.count > 1 ? Self.emptyPaneToken(pane) : nil }   // #2848: no row either
        return Self.rowID(t).flatMap(Self.dragToken)
    }

    /// #2848: the browser pane `token` drags: it has no row, so its own id is its payload, as an empty pane's.
    private func webPane(_ token: String) -> UUID? {
        layout.panes.first { $0.target?.webOwner != nil && Self.emptyPaneToken($0.id) == token }?.id
    }

    /// #1927: an empty pane's drag payload, matched only against this layout's empty panes (drop(_:into:at:in:)).
    static func emptyPaneToken(_ pane: UUID) -> String { "pane:" + pane.uuidString }

    /// #1492: the zone at `p` in pane of `size`; the split gate off, only the centre.
    func dropZone(at p: CGPoint, in size: CGSize) -> PaneDropZone {
        AgentPaneLayout.splitsEnabled ? PaneLayout.dropZone(at: p, in: size) : .centre
    }

    /// #1492: a drag over pane `pane` at `p` (its own coordinates): the indicator follows the zone.
    /// #2275: `token`, the dragged payload (nil: not known, as before): a zone whose drop would change nothing
    /// (dropChanges) shows no indicator and is refused (false).
    @discardableResult
    func dropOver(_ pane: UUID, at p: CGPoint, in size: CGSize, token: String? = nil) -> Bool {
        let z = dropZone(at: p, in: size)
        guard dropChanges(token, into: pane, zone: z) else { dropExit(pane); return false }
        if dropHover?.pane != pane || dropHover?.zone != z { dragHints.hover = (pane, z) }
        return true
    }

    /// #2275 (operator: a pane dragged over itself showed zones that did nothing): false when dropping `token` on pane
    /// `pane` in `zone` would leave every pane where it is, showing what it shows (the focus aside): the drop verbs'
    /// own layout (put, split with a move), on copies, compared by PaneLayout.looksLike. A pane's own pane on every zone,
    /// a session onto the pane already showing it, two empty panes' centres, an edge that puts a pane back where it is.
    /// True for an unknown token or pane (the drop decides, as before) and a refusal (its notice is a change). The hint
    /// layer, dropOver and drop(_:into:at:in:) all ask this, so they never disagree.
    /// #2282: during a drag (dragHints.active) the verdict is kept per (token, pane, zone) until the drag ends or the
    /// layout or pane area changes; drop(_:into:at:in:) never reads it (dropChangesFresh).
    func dropChanges(_ token: String?, into pane: UUID, zone: PaneDropZone) -> Bool {
        guard dragHints.active, let token else { return dropChangesFresh(token, into: pane, zone: zone) }
        let key = AgentDragHints.VerdictKey(token: token, pane: pane, zone: zone)
        if let v = dragHints.verdicts[key] { return v }
        let v = dropChangesFresh(token, into: pane, zone: zone)
        dragHints.verdicts[key] = v
        return v
    }

    /// Tests: how many verdicts were computed (not served from the memo).
    private(set) var dropVerdictComputes = 0

    private func dropChangesFresh(_ token: String?, into pane: UUID, zone: PaneDropZone) -> Bool {
        dropVerdictComputes += 1
        guard let token, layout.order.contains(pane) else { return true }
        let area = CGRect(origin: .zero, size: paneArea.size)
        let planned: Result<PaneLayout, PaneRefusal>
        if let source = layout.panes.first(where: { $0.target == nil && Self.emptyPaneToken($0.id) == token })?.id ?? webPane(token) {
            let mine = layout.panes.first { $0.id == source }?.target   // nil: an empty pane
            if AgentPaneLayout.splitsEnabled, case let .edge(side) = zone {   // as move(_:into:zone:)
                planned = layout.split(pane, side: side, target: mine, moving: source, minimum: paneMinimum, in: area)
            } else if let t = layout.panes.first(where: { $0.id == pane })?.target {
                planned = layout.put(t, in: source)
            } else if let mine {
                planned = layout.fill(mine, in: pane)   // #2848: a browser pane onto an empty one
            } else {
                return false   // two empty panes, or its own: nothing to swap
            }
        } else if let id = rows.first(where: { Self.dragToken($0.id) == token })?.id {
            if AgentPaneLayout.splitsEnabled, case let .edge(side) = zone {   // as drop(_:into:zone:)
                planned = layout.split(pane, side: side, target: target(id), minimum: paneMinimum, in: area)
            } else {
                planned = layout.fill(target(id), in: pane)   // #2294: as drop(_:into:zone:)'s centre
            }
        } else {
            return true
        }
        guard case let .success(l) = planned else { return true }
        return !l.looksLike(layout)
    }

    /// #2275: some zone of pane `pane` would change something for `token` (its drop hints are drawn).
    func dropChangesAny(_ token: String?, into pane: UUID) -> Bool {
        let zones: [PaneDropZone] = AgentPaneLayout.splitsEnabled
            ? [.centre, .edge(.left), .edge(.right), .edge(.up), .edge(.down)] : [.centre]
        return zones.contains { dropChanges(token, into: pane, zone: $0) }
    }

    /// #1492: the drag left pane `pane` (or ended there): its indicator goes; another pane's stays.
    func dropExit(_ pane: UUID) {
        if dropHover?.pane == pane { dragHints.hover = nil }
    }

    /// #1492: the dropped text `token` at `p` in pane `pane`: matched against this window's rows only (outside data is
    /// never parsed). False: no such draggable row, nothing changed but the indicator.
    @discardableResult
    func drop(_ token: String, into pane: UUID, at p: CGPoint, in size: CGSize) -> Bool {
        dropExit(pane)
        guard dropChangesFresh(token, into: pane, zone: dropZone(at: p, in: size)) else { return false }   // #2275: a no-op, #2282: fresh
        if let source = layout.panes.first(where: { $0.target == nil && Self.emptyPaneToken($0.id) == token })?.id {
            return move(source, into: pane, zone: dropZone(at: p, in: size))   // #1927
        }
        if let web = webPane(token) { return move(web, into: pane, zone: dropZone(at: p, in: size)) }   // #2848
        guard let id = rows.first(where: { Self.dragToken($0.id) == token })?.id else { return false }
        return drop(id, into: pane, zone: dropZone(at: p, in: size))
    }

    /// #1927: empty pane `source` dropped on pane `pane`, as a session pane's header drag: the centre swaps the two
    /// (`pane`'s session goes into `source`, `pane` is left empty), an edge closes `source` and splits `pane` on that side
    /// with a new empty pane. The pane the drop lands in takes the focus; a refusal is the split verbs' notice.
    /// #2848: a browser pane moves the same way, its target with it; onto an empty pane's centre it moves there (fill).
    @discardableResult
    func move(_ source: UUID, into pane: UUID, zone: PaneDropZone) -> Bool {
        dragHints.hover = nil
        guard !closed, parked == nil, AgentPaneLayout.splitsEnabled, layout.order.contains(pane) else { return false }
        let mine = layout.panes.first { $0.id == source }?.target
        let moved: Result<PaneLayout, PaneRefusal>
        if case let .edge(side) = zone {
            moved = layout.split(pane, side: side, target: mine, moving: source, minimum: paneMinimum,
                                 in: CGRect(origin: .zero, size: paneArea.size))
        } else if let t = layout.panes.first(where: { $0.id == pane })?.target, case let .success(put) = layout.put(t, in: source) {
            moved = put.focus(pane)
        } else if let mine {
            moved = layout.fill(mine, in: pane).flatMap { $0.focus(pane) }
        } else {
            moved = layout.focus(pane)   // two empty panes, or its own: nothing to swap
        }
        switch moved {
        case let .failure(r):
            paneRefusal = r
        case let .success(l):
            removing = nil; pendingSpawn = nil; newSession = nil
            if paneRefusal != nil { paneRefusal = nil }
            layout = l
            follow()
            focusSelection()
        }
        return true
    }

    /// #1492: row `id` dropped on pane `pane`. The centre (or any drop with the split gate off) is the title switcher's
    /// choose (put: a session shown in another pane swaps; #2294: onto an empty pane it moves, fill). An edge splits
    /// `pane` on that side with the row in the new
    /// pane (PaneLayout.split(_:side:); a session already shown elsewhere moves: its pane closes); a refusal
    /// is the split verbs' notice and nothing else changes. The pane the drop lands in takes the focus and the keys.
    @discardableResult
    func drop(_ id: AgentSidebar.RowID, into pane: UUID, zone: PaneDropZone) -> Bool {
        dragHints.hover = nil
        guard !closed, Self.dragToken(id) != nil, row(id) != nil, layout.order.contains(pane) else { return false }
        // #1817, #1895: a drop (a sidebar row or a pane header) retargets, or splits with a move, and is saved
        // #2294: the centre on an empty pane fills it: a session shown elsewhere moves (its old pane closes), no swap
        guard AgentPaneLayout.splitsEnabled, case let .edge(side) = zone else { choose(id, into: pane, fill: true); return true }
        switch layout.split(pane, side: side, target: target(id), minimum: paneMinimum,
                            in: CGRect(origin: .zero, size: paneArea.size)) {
        case let .failure(r):
            paneRefusal = r
        case let .success(l):
            // #1722: a refused unpark (9 layouts) keeps the pending state and arms, follows and focuses nothing
            if parked != nil { guard unpark(l) else { return true } } else { layout = l; autosave() }   // #1700: an edge drop on the single-pane view
            removing = nil; pendingSpawn = nil; newSession = nil
            if paneRefusal != nil { paneRefusal = nil }
            if case let .remote(h, n) = id { terminal.arm(AgentTerminalSpawn.remoteKey(host: h, name: n)) }
            follow()
            focusSelection()
        }
        return true
    }

    /// #845: a sidebar row's click: the human's pick, and the keyboard moves into it. #900 B2 step 6b1 (7.1, 15.0):
    /// `flags`, the click's event modifiers (outside data), are read only with the split gate on, and Option alone (no
    /// Command, Control or Shift) opens to the side; the gate off or any other set is today's click.
    func click(_ id: AgentSidebar.RowID, flags: @autoclosure () -> NSEvent.ModifierFlags = []) {
        if AgentPaneLayout.splitsEnabled, flags().intersection([.command, .option, .control, .shift]) == .option {
            return openToTheSide(id)
        }
        select(id)
        focusSelection()
    }

    /// R900-6b1-a: the flags a row Button's action may read: a plain SwiftUI Button runs its action on the left mouse up
    /// of the click it tracked (the down is the same click's), so only those two give their flags; a key (Full Keyboard
    /// Access), a flagsChanged, any other event or none (an accessibility press has no event of its own) gives [].
    static func clickFlags(_ e: NSEvent?) -> NSEvent.ModifierFlags {
        guard let e, e.type == .leftMouseUp || e.type == .leftMouseDown else { return [] }
        return e.modifierFlags
    }

    /// #900 B2 step 6b1 (7.1 rule 3, 3.3, 15.0): Option-click and the row menu's "Open to the Side". Gate off, a History
    /// row or an id no longer in the list: the plain click. Gate on: the layout's own show(.side) (rule 1 focuses a pane
    /// already showing it). A refusal (the cap, no room) is the key's refused split: the notice alone; layout,
    /// selection, the New session form and the keys stay.
    func openToTheSide(_ id: AgentSidebar.RowID) {
        let sp = Perf.begin("agents.paneOpen")   // #2077
        defer { Perf.end("agents.paneOpen", sp) }
        // #3282: a session of another Mac too, armed by `select` as a click arms it. One that left the list while its menu
        // was open: nothing, so its pane never takes the place of the one in front.
        if case .remote = id {
            guard row(id) != nil else { return }
            guard AgentPaneLayout.splitsEnabled else { return click(id) }
        } else {
            guard AgentPaneLayout.splitsEnabled, case .live = id, row(id) != nil else { return click(id) }
        }
        if case let .failure(r) = showing(id, placement: .side) { paneRefusal = r; return }
        select(id, placement: .side)
        focusSelection()
    }

    /// #2789: why `openBeside` put no pane on screen; the raw value is ctl layout.beside's `reason`.
    enum BesideRefusal: String, Error, CaseIterable {
        case splitsOff = "splits-off"
        case windowClosed = "window-closed"
        case formOpen = "form-open"
        case zoomed
        case besideNotShown = "beside-not-shown"
        case paneCap = "pane-cap"
        case noRoom = "no-room"
        case layoutCap = "layout-cap"
        /// #2876: an agent's pane would take the field the person types in. In the words of every other command that holds back.
        case fieldOpen = "the person uses something in Agent Sessions that this change would close: try again when they are done"
    }

    /// #2789: the pane `openBeside` made, for its undo. `view`: it was made from the single-pane view, so the layout is the
    /// call's own: that layout as made, and the one parked under the view; nil when the pane went into a saved layout.
    struct BesidePane {
        let pane: UUID
        let view: (made: PaneLayout, parked: PaneLayout)?
    }

    /// #2789: session `key` in a new pane beside the pane that shows `other`, and nothing else moved: the focused pane,
    /// the selection, the keys, a focus still pending and the New session form stay (no select, no focusSelection; adopt
    /// asks for the keys only when the focus moved). The new pane; nil: a pane on screen shows the session already.
    /// A refusal writes nothing, the notice line included. In a zoom the other panes are not on screen, so it is refused
    /// even for a session the layout holds. From the single-pane view (`parked`) the view and the new pane are saved as a
    /// new layout, as Open to the Side does: it keeps the view's id, so the shown pane keeps its runtime and terminal.
    func openBeside(_ key: AgentSessionKey, beside other: AgentSessionKey) -> Result<BesidePane?, BesideRefusal> {
        let r = openPane(target(.live(key)), beside: layout.pane(showing: target(.live(other))))
        // #3642: also the pane that the start of the session (landUnseen) opened for the agent before this call.
        if case let .success(new) = r,
           let made = new ?? agentPanes.last(where: { $0.made.pane == layout.pane(showing: target(.live(key))) })?.made {
            shellPanes.removeAll { $0.made.pane == made.pane }
            shellPanes.append((made, key, now()))
        }
        return r
    }

    /// #3642: the panes an agent opened with layout.beside, each until its session has ended. In memory only.
    private var shellPanes: [(made: BesidePane, key: AgentSessionKey, at: TimeInterval)] = []

    /// #3642: a pane of `shellPanes` whose session was a shell closes once History has its end, as closeBeside closes one. It
    /// keeps its card for good when an agent ran in it, when it failed within 2 s of its start, or as the last pane. It waits
    /// for a later refresh while the New session form is open in it, the person types in a field that a close could end, or
    /// its layout is not shown or is being renamed.
    private func closeEndedShells(_ sessions: [AgentSession], _ history: [DchHistoryRecord]) {
        for (made, key, at) in shellPanes {
            let pane = made.pane, t = target(.live(key))
            func done() { shellPanes.removeAll { $0.made.pane == pane } }
            let home = [layout] + (layouts?.layouts ?? [])
            guard home.contains(where: { $0.panes.contains { $0.id == pane && $0.target == t } }) else { done(); continue }
            // `at`: a record of an earlier session of the name is not its end. A store just bound lists nobody yet.
            guard !sessions.contains(where: { $0.key == key }), layout.pane(showing: t) == pane,
                  let r = history.filter({ $0.key == key && $0.ended > 0 && $0.ended >= at - Self.recordSlack })
                      .max(by: { $0.ended < $1.ended }) else { continue }
            guard Self.endedAsShell(r), layout.panes.count > 1 else { done(); continue }
            guard !typesInPaneField, layoutRenaming != layout.id, newSession == nil || layout.focused != pane else { continue }
            done()
            func close() { _ = undoPane(made, ended: true) || undoPane(BesidePane(pane: pane, view: nil), ended: true) }
            // The keys in the ended shell go on with the focus; any others stay where they are.
            if layout.focused == pane, webKeys?.fieldHasKeys != true { close() } else { keepingTypedKeys(close) }
        }
    }

    /// #3642: no agent in it, and not a failure by itself within 2 s: the person should see that one never ran.
    nonisolated static func endedAsShell(_ r: DchHistoryRecord) -> Bool {
        r.agent == nil && r.codex == nil && !AgentIsland.isInteractiveClaude(r.argv) && !AgentIsland.isInteractiveCodex(r.argv)
            && (AgentIsland.endedOnPurpose.contains(r.end) || r.ended - r.started > 2)
    }

    /// #2848: `key`'s browser pane beside the pane that shows the session itself, by openBeside's own rules and refusals.
    /// `byAgent`: #2876: no new pane while it would take the field the person types in.
    func openWebPane(of key: AgentSessionKey, byAgent: Bool = false) -> Result<BesidePane?, BesideRefusal> {
        openPane(.web(dir: key.dir, name: key.name), beside: layout.pane(showing: target(.live(key))), byAgent: byAgent)
    }

    /// #2792: the person hid the browser pane of `key`: here, or in another layout while this one has none.
    func hidesWebPane(of key: AgentSessionKey) -> Bool {
        let t = PaneTarget.web(dir: key.dir, name: key.name)
        return layout.pane(showing: t) == nil && (layout.hides(t) || layouts?.layouts.contains { $0.hides(t) } == true)
    }

    /// #2792: `key`'s browser pane out of sight, its pages kept; saved as a close is. False: it is not here, or its session is not.
    @discardableResult
    func hideWebPane(of key: AgentSessionKey) -> Bool {
        let t = PaneTarget.web(dir: key.dir, name: key.name), shown = layout.focused
        guard !closed, let pane = layout.pane(showing: t), let l = layout.hiding(t) else { return false }
        keyFocus = .pane
        adopt(l)
        autosave()
        cancelFormOfClosed(pane, shown: shown)
        return true
    }

    /// A new browser pane is here: one that is hidden in a layout its session has left would keep the pages after a Close Pane.
    private func forgetHidden(_ t: PaneTarget) {
        guard let key = t.webOwner, var s = layouts else { return }
        for i in s.layouts.indices where s.layouts[i].sessionPane(key) == nil { s.layouts[i].hidden.removeAll { $0.pane.target == t } }
        autosave(s)   // no change writes nothing
    }

    /// #2853: why the person's browser pane did not open, over `pane`, where they clicked.
    func refuseWebPane(_ words: String, at pane: UUID?) {
        if let pane { focusPane(pane) }
        paneRefusal = .web(words)
    }

    private func openPane(_ t: PaneTarget, beside other: UUID?, byAgent: Bool = false) -> Result<BesidePane?, BesideRefusal> {
        if byAgent, !closed, AgentPaneLayout.splitsEnabled, let key = t.webOwner, hidesWebPane(of: key) { return .success(nil) }   // #2792: only the person shows it
        guard AgentPaneLayout.splitsEnabled else { return .failure(.splitsOff) }
        guard !closed else { return .failure(.windowClosed) }
        guard newSession == nil else { return .failure(.formOpen) }
        if layout.hides(t) {
            switch layout.showing(t, minimum: paneMinimum, in: CGRect(origin: .zero, size: paneArea.size)) {
            case .failure(let why): return .failure(why == .cap ? .paneCap : .noRoom)
            case let .success(l):
                adopt(l)
                return .success(nil)
            }
        }
        guard layout.zoomed == nil else { return .failure(.zoomed) }
        // In the layout but not drawn: the window is too small for its panes (3.4), so there is no room for it.
        if let p = layout.pane(showing: t) { return shownPanes.contains(p) ? .success(nil) : .failure(.noRoom) }
        guard let host = other else { return .failure(.besideNotShown) }
        if byAgent, secondPaneEndsTyping { return .failure(.fieldOpen) }
        if byAgent, typesInPaneField, webKeys?.typedAsk != nil { return .failure(.fieldOpen) }   // #2879: the bar under a page
        switch layout.beside(host, target: t, minimum: paneMinimum, in: CGRect(origin: .zero, size: paneArea.size)) {
        case .failure(.cap): return .failure(.paneCap)
        case .failure: return .failure(.noRoom)   // the pane exists and the target is in none: only the room is left
        case let .success(l):
            guard let made = l.pane(showing: t) else { return .failure(.noRoom) }   // never: beside just made it
            let home = parked
            // Last in line for a terminal client until the person focuses it: over the cap (11.3) it is the new pane that
            // waits on Connect, never one that was attached.
            focusedAt[made] = -1
            if home != nil {
                // Not unpark: it puts the cap in the notice line. The gate, the store and the id are good here: the cap only.
                guard addLayout({ _ in l }) == nil else {
                    focusedAt[made] = nil
                    return .failure(.layoutCap)
                }
            } else {
                adopt(l)
            }
            forgetHidden(t)
            return .success(BesidePane(pane: made, view: home.map { (layout, $0) }))
        }
    }

    /// #2789, layout.beside's undo: closes `b`'s pane while the active layout still has it with session `key` in it. False
    /// (nothing changed): it was closed, retargeted, is the last pane, is in a layout left since, or the person has the
    /// New session form open in it. A pane the person focused since hands the focus on, as Close Pane does; any other
    /// close moves none. A saved layout is never deleted, however few panes it is left with (closedToOne is Close Pane's).
    /// A layout the call made goes, and the single-pane view is back over the parked one as saved now; False too when the
    /// person changed anything in it but the focus, is renaming it, or deleted the parked one. A zoom on another pane stays (#2807),
    /// where Close Pane unzooms (7.3).
    func closeBeside(_ b: BesidePane, showing key: AgentSessionKey) -> Bool {
        let pane = b.pane
        guard !closed, layout.pane(showing: target(.live(key))) == pane, newSession == nil || layout.focused != pane,
              undoPane(b) else { return false }
        return true
    }

    /// #2848: openWebPane's undo, by closeBeside's own rules. A browser pane of the session in another layout stays.
    func closeBeside(_ b: BesidePane, webOf key: AgentSessionKey) -> Bool {
        guard !closed, webOwner(b.pane) == key, newSession == nil || layout.focused != b.pane else { return false }
        return undoPane(b)
    }

    /// #2848: `key`'s last page is gone: its browser pane closes in every layout. The focus moves only when it had it. An
    /// only pane goes empty. A session left alone is shown on its own as after Close Pane, but in the pane it is in, so its
    /// terminal stays attached. False, nothing changed: no layout holds the pane, or the New session form is open in it.
    @discardableResult
    func closeWebPane(of key: AgentSessionKey) -> Bool {
        // Asked of the saved layouts: from webPaneGone the pane is out of them while `layout` may still hold it.
        guard !closed, layouts?.webOwners.contains(key) == true, newSession == nil || webOwner(layout.focused) != key else { return false }
        dragEnded()   // R900-5a-1: the drag's save lands before the store is read
        let t = PaneTarget.web(dir: key.dir, name: key.name)
        if offEmptied?.target == t { offEmptied?.target = nil }   // the island off emptied it in memory only
        if var s = layouts {
            for i in s.layouts.indices where s.layouts[i].id != layout.id { s.layouts[i] = s.layouts[i].without(t) ?? s.layouts[i] }
            parked = parked.map { $0.without(t) ?? $0 }
            autosave(s)
        }
        guard var l = layout.without(t) else {
            // #2849: nothing is left to go back to under the single-pane view (the only layout, one pane): the view is the
            // layout now, so its session is saved and the next picks are.
            if let home = parked, layoutRows == nil, store != nil, layoutRenaming != home.id,
               case let .success(out)? = layouts?.storing(layout)?.deleting(home.id) {
                autosave(out)
                parked = nil
            } else {
                autosave()
            }
            return true
        }
        if AgentPaneLayout.splitsEnabled, store != nil, parked == nil, layoutRenaming != l.id, l.panes.count == 1, l.hidden.isEmpty,
           Self.rowID(l.panes.first?.target) != nil, case let .success(out)? = layouts?.deleting(l.id), let home = out.activeLayout {
            parked = home   // before the save, which tells webPaneGone
            autosave(out)
            l.name = nil
        }
        adopt(l)
        return true
    }

    /// closeBeside's close, once the pane is known to be the one the call opened.
    /// #3642: `ended`, its shell did: the layout the call made also goes when the person only sized or zoomed its panes.
    private func undoPane(_ b: BesidePane, ended: Bool = false) -> Bool {
        guard case var .success(l) = layout.close(b.pane) else { return false }
        // #2807: a zoom the person made on another pane since stays. Still focused is what keeps zoomed == focused (7.4).
        if l.panes.count > 1, layout.zoomed == l.focused { l.zoomed = l.focused }
        if let v = b.view {
            var now = layout
            now.focused = v.made.focused
            if ended, now.panes == v.made.panes { (now.tree, now.zoomed) = (v.made.tree, v.made.zoomed) }
            guard now == v.made, layoutRenaming != now.id, let s = layouts,
                  let home = s.layouts.first(where: { $0.id == v.parked.id }),
                  case let .success(out) = s.deleting(now.id).flatMap({ $0.activate(home.id) }) else { return false }
            autosave(out)
            parked = home
        }
        adopt(l)
        return true
    }

    /// QA #694 INFO-2: the human took the keys elsewhere (a sidebar mouse-down, a rename) before a
    /// focus asked for landed (a terminal still attaching): it never lands.
    func dropPendingFocus() {
        terminal.dropPendingFocus()
        pendingResume = nil   // #1924
        dropAwaitedRow()   // #3296
    }

    /// Up/down: the next or previous shown row across groups, clamped; from none, the first.
    /// #3178: a remote row is only shown (its Attach card); Return attaches it (attachShown).
    func move(_ delta: Int) {
        let ids = navigableIDs
        guard !ids.isEmpty else { return }
        // #900 B2 step 4 (7.1, OQ-1): with the gate on and several panes the step goes through PaneLayout.walk: a row
        // shown in another pane is skipped and the end is a no-op (no wrap). One pane or the gate off: today's walk.
        if AgentPaneLayout.splitsEnabled, layout.panes.count > 1 {
            if let t = layout.walk(ids.map { target($0) }, down: delta > 0), let id = Self.rowID(t) { select(id, arms: false) }
            return
        }
        guard let sel = selection, let i = ids.firstIndex(of: sel) else { return select(ids[0], arms: false) }
        select(ids[min(max(i + delta, 0), ids.count - 1)], arms: false)
    }

    /// #1342: the sidebar's drawn rows by section. #1785: built once per real change, never per selection or draw.
    /// Inputs: `sections` and `store` (their didSets clear it). `drawnBuilds` counts the builds.
    var drawnItems: [String: [AgentSidebar.Item]] {
        if let m = drawnMemo { return m }
        let drawn = AgentSidebar.items(sections)
        drawnMemo = drawn
        drawnBuilds += 1
        return drawn
    }
    private var drawnMemo: [String: [AgentSidebar.Item]]? { didSet { numberedMemo = nil } }
    private(set) var drawnBuilds = 0

    /// #1785: the numbered items and their chips, rebuilt only when `drawnItems` is (its memo's didSet clears this one),
    /// a fold (`collapsed`) or the mode (Mini folds nothing) changes. `numberedBuilds` counts the builds.
    private var numbered: (items: [AgentSidebar.Item], numbers: [AgentSidebar.RowID: Int]) {
        let drawn = drawnItems
        if let m = numberedMemo, m.collapsed == collapsed, m.mode == sidebarMode { return (m.items, m.numbers) }
        let items = Array(sections.filter { !isCollapsed($0.id) }.flatMap { drawn[$0.id] ?? [] }
            .filter { $0.rows.first.map { $0.session != nil || $0.remote != nil } ?? false }.prefix(18))   // #3191: other Macs' too
        let numbers = Dictionary(items.enumerated().map { ($1.id, $0 + 1) }) { a, _ in a }
        numberedMemo = (collapsed, sidebarMode, items, numbers)
        numberedBuilds += 1
        return (items, numbers)
    }
    private var numberedMemo: (collapsed: Set<String>, mode: AgentSidebarMode, items: [AgentSidebar.Item],
                               numbers: [AgentSidebar.RowID: Int])?
    private(set) var numberedBuilds = 0

    /// #1110: the rows Command-1...9 select (#1470: then Option-Command-1...9), from the list the sidebar draws: the live rows
    /// it shows, top to bottom across its sections, the first 18. A folded section's rows are not shown, so not numbered;
    /// History never is (#1785: cached).
    func numberedItems() -> [AgentSidebar.Item] { numbered.items }

    /// The numbered rows' ids.
    var numberedIDs: [AgentSidebar.RowID] { numberedItems().map(\.id) }

    /// The sidebar row's chip: its 1-based number, nil for an unnumbered row.
    func number(_ id: AgentSidebar.RowID) -> Int? { numbers[id] }

    /// #1111: every chip by row id (#1785: built with the numbered items, not per draw).
    var numbers: [AgentSidebar.RowID: Int] { numbered.numbers }

    /// ⌘<n>: the n-th numbered row, the human's pick, and the keyboard into its pane (as a click). False: no row there,
    /// nothing changes.
    @discardableResult
    func selectNumbered(_ n: Int) -> Bool {
        let items = numberedItems()
        guard n >= 1, n <= items.count, let id = items[n - 1].rows.first?.id else { return false }
        click(id)
        return true
    }


    /// The "Open in terminal" buttons: a live session only. False: nothing to open (a History
    /// row, none). QA #668 F1: nor an ended
    /// session's held row (`dch -n <name>` would start a new session of that name).
    @discardableResult
    func openSelected() -> Bool {
        guard let s = focusedLive else { return false }   // 4.3: resolved now; only `.live` opens (never `dch -n`)
        openSession(s)
        return true
    }

    // MARK: #822 Transcript | Terminal

    nonisolated static func terminalKey(_ k: AgentSessionKey) -> String { "\(k.dir)\t\(k.name)" }

    /// #1471: Terminal is the only mode. True: a live local or remote row; false: nothing can attach (History, an ended
    /// session's held row, none), so no terminal card shows where no terminal can be.
    var paneHasTerminal: Bool { !focusedEnded && (selectedRow?.session != nil || selectedRow?.remote != nil) }

    // MARK: #847 New session

    /// The form in the detail pane; nil: not shown.
    @Published private(set) var newSession: AgentNewSessionForm?
    /// Bumped by every open: the form's Name field takes the keys (⌘N on an open form too).
    @Published private(set) var newSessionFocus = 0
    /// #2058: the form's local Start, from the click until its row lands: the pane shows that session's terminal at once,
    /// typeable, while the form waits unseen (a failure brings it back with dch's line). A remote Start keeps the form.
    var launchKey: AgentSessionKey? {
        guard let k = newSession?.starting, AgentTerminalSpawn.remoteHost(k) == nil else { return nil }
        return k
    }
    /// #2058: dch answered the Start of this key: an attach for it may run its client now.
    private var launchAnswered: AgentSessionKey?
    /// A session the window started: on the refresh its row shows, it is selected in Terminal with the keys.
    /// Dropped by a manual pick, the form reopening and after `spawnSlack`.
    /// #948 F3: `asked`, the request's time (a record that landed since is this start's).
    private(set) var pendingSpawn: (key: AgentSessionKey, at: TimeInterval, asked: TimeInterval)? {
        didSet {
            spawnSeen = false
            // #2142: landed, expired or dropped: the card's loader goes. A tuple @Published sends on every write, nil
            // over nil too, so only a set one is cleared (a plain pick or form open publishes as before).
            if pendingSpawn == nil, shellLoading != nil { shellLoading = nil }
            // #887 (QA #747 INFO-1): the slack has its own deadline, not the next refresh (the 30 s age clock).
            spawnDeadline?.invalidate()
            spawnDeadline = pendingSpawn == nil || closed ? nil
                : scheduleDeadline(Self.spawnSlack + 0.5) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
        }
    }
    static let spawnSlack: TimeInterval = 15
    /// #1096 4: the deadline's timer; a test records the interval it asks for (no wall clock).
    var scheduleDeadline: (TimeInterval, @escaping @Sendable (Timer) -> Void) -> Timer = {
        let t = AgentWindowModel.makeSpawnDeadline($0, $1)
        RunLoop.main.add(t, forMode: .default)
        return t
    }
    /// #1637: the spawn deadline, built but not scheduled. The "ended at once" text lands a moment late at worst, so
    /// 10 % slack lets macOS coalesce the wakeup.
    static func makeSpawnDeadline(_ every: TimeInterval, _ fire: @escaping @Sendable (Timer) -> Void) -> Timer {
        let t = Timer(timeInterval: every, repeats: false, block: fire)
        t.tolerance = every / 10
        return t
    }
    /// #2142: a quick shell from the click until its row lands (or it fails): the pane whose card shows the loader in
    /// place of its pills.
    @Published private(set) var shellLoading: (pane: UUID, key: AgentSessionKey)?
    /// #1096 1c: the store listed the pending start while the window was hidden (its sink runs, the rebuild does not).
    private(set) var spawnSeen = false
    private func seeSpawn(_ sessions: [AgentSession]) {
        for i in unseenStarts.indices where sessions.contains(where: { $0.key == unseenStarts[i].key }) { unseenStarts[i].seen = true }   // #2857
        guard !visible, let p = pendingSpawn, sessions.contains(where: { $0.key == p.key }) else { return }
        spawnSeen = true
    }
    /// #1096 1a: the form's start that expired unlisted; its row listing later lands it.
    private(set) var lateSpawn: AgentSessionKey?
    /// #1434 (R1096-s1): the form as it was when its start expired; an edit since keeps the late row from landing.
    private var lateForm: AgentNewSessionForm?
    /// Fires once just past `spawnSlack` after the answer; a hidden window lands or expires the spawn when shown again.
    private(set) var spawnDeadline: Timer?
    /// QA #747 INFO-1: dch --spawn answers 0 for a session whose program already exited, the same as for one that runs.
    /// #948 F3: with the end of a record of that name that landed after the start ("exit 127"), in brackets.
    /// #1096 4: `command` false (a quick shell: nothing typed): no "check the command".
    nonisolated static func notListedText(_ name: String, end: String = "", command: Bool = true) -> String {
        "\(name) ended at once or never started" + (command ? ": check the command" : "") + (end.isEmpty ? "" : " (\(end))")
    }
    /// #1434 (R1096-s1): the late row listed over a form the person edited since: it stays, and says so.
    nonisolated static func startedAfterAllText(_ name: String) -> String {
        "\(name) started after all: it is in the list"
    }
    /// #948 F3: a start that never listed, waiting for the one History read after its deadline.
    private(set) var unlisted: (key: AgentSessionKey, asked: TimeInterval)?
    /// QA #713 INFO-4: numbers every spawn; the form keeps its own (`request`), a quick shell has none.
    private var requests = 0
    /// QA #713 INFO-4 (d): the names this window spawned until the poll lists them: in flight (.infinity), then for
    /// `spawnSlack` after the answer. A second quick shell before the next poll takes the next free name.
    private var claimed: [String: TimeInterval] = [:]
    /// The island's one --spawn (its gate, runner key, env and failure line).
    lazy var spawnSession: (_ folder: String, _ command: [String], _ name: String?,
                            _ done: @escaping @MainActor @Sendable (AgentSessionKey?, String?) -> Void) -> AgentSessionKey? = {
        [weak self] in self?.island().spawn(in: $0, command: $1, name: $2, group: self?.newSessionGroupArg, done: $3)
    }
    /// #847 D3.7: a first message into a started session, then `then`: the island controller's sayFirst (#1369).
    /// #1370 (R1369 rider): a failure seeds the draft at once when that session is the selected one (follow() seeds
    /// the others when they are selected later).
    /// #1877: `then` gets the controller's outcome (nil when sent, else why not). #1992: `codex`, a Codex session's.
    lazy var sayFirst: (_ key: AgentSessionKey, _ text: String, _ codex: Bool,
                        _ then: (@MainActor (_ notSent: String?) -> Void)?) -> Void = {
        [weak self] key, text, codex, then in
        self?.island().sayFirst(key, text, codex: codex) { @MainActor [weak self] why in
            self?.showUnsentFirst(key, selectedOnly: true)
            then?(why)
        }
    }
    /// #847 D2.4: the prompt as last typed, kept across Cancel while the window lives; a Start that takes it drops it.
    /// Never persisted: a prompt can hold anything.
    private(set) var lastPrompt = ""
    var folderExists: (String) -> Bool = { AgentIsland.isFolder($0) }
    var home = NSHomeDirectory()
    var shell = ProcessInfo.processInfo.environment["SHELL"]

    /// ⌘N, +, the empty state's pill: the form, prefilled (#2526: newSessionStart's folder,
    /// no name: #1731 it is typed, the island's command setting, else its inference). Open already: its Name field.
    /// #2063: `group`, a group header's New session here: the form's Group picker opens on it (an open form takes it too).
    func openNewSession(folder: String? = nil, group: String? = nil) {
        newSessionFocus += 1
        if !isUnseen { dropAwaitedRow() }   // #3296
        guard newSession == nil || launchKey != nil else {   // #2058: over a started pane, a new form
            if let group { setNewSessionGroup(group) }
            return
        }
        guard store?.verbGate("create").isOK == true else {   // R2 F2: the one gate check for ⌘N, + and the pill (#2507: create)
            store?.verbGate("create").refusal.map { sayOnDirLine("Controls \($0)", until: .gate) }   // #887: Command-N says why too
            return
        }
        if !isUnseen { dropStart() }   // #2852: an agent start on its own leaves the start of the person alone
        let typed = EngineSettings.current.agentIslandNewSessionCommand
        newSessionTookKeys = sessionHasKeys
        let pick = folder == nil ? newSessionStart : nil   // #2526: the one folder rule
        newSession = AgentNewSessionForm(folder: AgentNewSession.abbreviate(folder ?? pick?.folder ?? home, home: home),
                                         command: typed.isEmpty ? "claude" : typed,
                                         prompt: lastPrompt)   // #847 D2.4
        newSession?.group = group
        newSession?.status = pick?.note   // #2526: This folder is missing: the form says so
        if !isUnseen { follow() }   // P1b: the form covers the pane, so the terminal detaches (its view leaves the window)
        guard typed.isEmpty else { return }
        island().newSessionCommand { [weak self] argv in
            guard let self, var f = self.newSession, f.starting == nil, f.command == "claude" else { return }
            f.command = AgentIsland.shellLine(argv)
            self.newSession = f
        }
    }

    private func dropStart() {
        pendingSpawn = nil
        lateSpawn = nil; lateForm = nil   // #1434 (R1096-i1): a reopened form is not the one that said it never started
        clearDirLine()   // #948 F2: the form says its own status
    }

    /// Cancel, Esc: the pane again, its terminal re-attached (a fresh client: dch redraws the screen), and the keys
    /// back in the session when the form took them from it.
    /// R2 F5: after a Start's answer (the form waits for the row), Cancel drops the pending selection too.
    func cancelNewSession() {
        if isUnseen { newSession = nil; return }   // #2852: it covered nothing
        if let k = newSession?.starting { remoteStarts[k]?.stop() }   // #3293: its images stop, and nothing starts any more
        if newSession?.starting != nil, pendingSpawn?.key == newSession?.starting { pendingSpawn = nil }
        newSession = nil
        follow()
        if newSessionTookKeys { focusSelection() }
    }

    /// P1b: the form opened while the keys were in the selected session (its terminal or page) or asked for it.
    private var newSessionTookKeys = false
    private var sessionHasKeys: Bool {
        if terminal.focusPending || webKeys?.pageHasKeys == true { return true }
        return terminal.view.map { $0.window?.firstResponder === $0 } ?? false
    }

    var newSessionDefaultFolder: String { newSessionStart.folder }

    /// #2526: the folder ⌘N's form, ⇧⌘N, [>_] and an empty pane's New shell start in: AgentNewSession.startFolder on the
    /// Settings choice, the focused session (newSessionFocused), the last used folder and This folder.
    var newSessionStart: AgentNewSession.StartPick {
        AgentNewSession.startFolder(mode: EngineSettings.current.agentWindowNewSessionStart, focused: newSessionFocused,
                                    last: EngineSettings.current.agentWindowNewSessionFolder,
                                    fixed: EngineSettings.current.agentWindowNewSessionFixedFolder, home: home, exists: folderExists)
    }

    /// #2526: the focused pane's live session (Ended or a History record: none); an empty focused pane (after Split, or
    /// its card's New shell) reads the pane focused before it (`folderPane`) while that pane still shows a live session.
    var newSessionFocused: AgentNewSession.FocusedFolder? {
        if focusedTarget != nil || selection != nil {
            // A remote row's folder is that Mac's: the picker never starts here in it (it falls back).
            if let r = selectedRow?.remote, !r.ended { return AgentNewSession.FocusedFolder(start: r.cwd, remote: true) }
            guard !focusedEnded, let s = selectedRow?.session else { return nil }
            return AgentNewSession.FocusedFolder(live: transcript.cwd, start: s.cwd)
        }
        guard let p = folderPane, let target = layout.panes.first(where: { $0.id == p })?.target else { return nil }
        switch target {
        case .remote, .history, .web: return nil   // another Mac's, or no live session: the fallback
        case let .session(dir, name):
            guard let s = store?.sessions.first(where: { $0.key == AgentSessionKey(dir: dir, name: name) }) else { return nil }
            return AgentNewSession.FocusedFolder(live: runtimes[p]?.transcript.cwd, start: s.cwd)
        }
    }

    /// #2526: the pane that had the focus before the focused one, kept while it showed something (layout's didSet).
    private(set) var folderPane: UUID?

    func setNewSessionFolder(_ s: String) { newSession?.folder = s }

    /// #1731: no generated name: an empty one (after trim) is refused at Start.
    func setNewSessionName(_ s: String) {
        newSession?.name = s
        newSession?.nameEdited = !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // #2063: Automatic's group, on a name change only (split's rule and its compiled-pattern cache).
        let auto = AgentIsland.patternGroup(newSessionName, groups: store?.sessionGroups ?? [])?.name
        if newSession?.autoGroup != auto { newSession?.autoGroup = auto }
    }

    func setNewSessionCommand(_ s: String) { newSession?.command = s }

    /// #1997, #2198: the Agent row's pick sets the whole field from that agent's setting (AgentNewSession.command).
    func pickNewSessionAgent(_ a: AgentNewSession.Agent) { setNewSessionCommand(AgentNewSession.command(for: a)) }

    /// #1809: `draft: false` (an agent's sessions.new) fills the form only: the person's kept draft stays.
    func setNewSessionPrompt(_ s: String, draft: Bool = true) {
        guard newSession != nil, newSession?.starting == nil else { return }
        newSession?.prompt = s
        newSession?.imageNote = nil   // #1836: cleared on the next edit
        if draft { lastPrompt = s }
    }

    /// #1822: where a pasted prompt image is written; nil (the XCTest default): an image paste is not taken.
    var promptImagesDir: URL? = AgentPromptImages.defaultDir

    /// #1836: an image paste's encode starts: Start waits until `addNewSessionPromptImages` ends it.
    func beginNewSessionPromptPaste() { newSession?.pasting += 1 }

    /// #1822: images written by a paste in the prompt (their paths already inserted there); thumbnails built here, on main.
    /// #1836: ends the paste's wait and sets the status line for what failed, was skipped or refused.
    /// shortcut: a form closed and reopened mid-paste takes the old paste's end as its own; upgrade if that shows.
    func addNewSessionPromptImages(_ out: AgentPromptImages.Outcome) {
        guard newSession != nil else { return }
        endNewSessionPromptPaste()
        newSession?.images += out.made.map { AgentPromptImages.Pasted(path: $0.path, thumb: $0.thumb.flatMap(NSImage.init(data:))) }
        newSession?.imageNote = out.note
    }

    /// #1863 n173 (c): a paste's end with nothing for the form (its images, its note): Start stops waiting for it.
    func endNewSessionPromptPaste() { newSession?.pasting = max(0, (newSession?.pasting ?? 0) - 1) }

    /// #1822: a chip's x: its path leaves the prompt and the chip goes (the file stays for the age prune).
    func removeNewSessionPromptImage(_ path: String) {
        guard let f = newSession, f.starting == nil else { return }
        newSession?.images.removeAll { $0.path == path }
        setNewSessionPrompt(AgentPromptImages.removing(path, from: f.prompt))
    }

    /// #1992: an interactive Codex (AgentIsland.isInteractiveCodex) on this Mac: a first prompt, no name, no images.
    var newSessionCodex: Bool {
        guard let f = newSession, f.host == nil else { return false }
        return AgentIsland.isInteractiveCodex(AgentNewSession.argv(f.command, shell: shell))
    }

    /// #1992: the form's prompt takes effect: a Claude or a Codex. #3293: on another Mac too, from dch 1.308.0 here.
    var newSessionTakesPrompt: Bool {
        newSession?.host == nil ? newSessionClaude || newSessionCodex : newSessionClaudeThere || newSessionCodexThere
    }

    /// #3293: images go with the prompt: a Claude, wherever it runs.
    var newSessionTakesImages: Bool { newSessionClaude || newSessionClaudeThere }

    /// #3293: the same rules for the command another Mac runs. Apart from newSessionClaude and newSessionCodex, which
    /// sessions.new reads for its command on this Mac.
    private var newSessionClaudeThere: Bool { runsThere(AgentIsland.isInteractiveClaude) }
    private var newSessionCodexThere: Bool { runsThere(AgentIsland.isInteractiveCodex) }
    private func runsThere(_ rule: ([String]) -> Bool) -> Bool {
        guard let f = newSession, f.host != nil, remoteTakesPrompt else { return false }
        return rule(AgentNewSession.argv(f.command, shell: nil))
    }

    /// #847 D6.1: an interactive Claude (AgentIsland.isInteractiveClaude, the rule naming() uses) on this Mac.
    var newSessionClaude: Bool {
        guard let f = newSession, f.host == nil else { return false }
        return AgentIsland.isInteractiveClaude(AgentNewSession.argv(f.command, shell: shell))
    }

    static let plainShellRefusal = "Clear the prompt to start a plain shell"

    /// #847 D6.2: the form's New shell would drop a typed prompt silently: refused while it holds and takes effect
    /// (#1392: the effective value, as the editor shows it; Start ignores it when not Claude).
    var newSessionShellRefusal: String? {
        guard let f = newSession,
              newSessionTakesPrompt && !f.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Self.plainShellRefusal
    }

    func chooseNewSessionFolder() {
        guard newSession?.host == nil else { return }   // #1323: this Mac's chooser; another Mac's folder is typed
        island().chooseFolder(.init(prompt: AgentIslandController.FolderAsk.choose) { [weak self] path in
            guard let self, let path, self.newSession?.starting == nil else { return }
            self.setNewSessionFolder(AgentNewSession.abbreviate(path, home: self.home))
        })
    }

    /// The live sessions' and records' names in the spawn dir, from this window's store.
    var spawnTaken: Set<String> {
        guard let store else { return [] }
        let t = now(), own = newSession?.starting?.name.lowercased()
        // R2-1: the name the open form is starting is not taken for that form (its claim, or a poll listing it early).
        return AgentIsland.spawnTaken(dir: island().spawnDir(), sessions: store.sessions, history: store.history)
            .union(claimed.filter { t - $0.value <= Self.spawnSlack }.keys).filter { $0.lowercased() != own }
    }

    // MARK: #2063 Group picker

    /// The picker's groups: AgentNewSession.groupChoices (#2085: another Mac too, from dch 1.202.0). Empty: no picker.
    /// #3293: another Mac's own groups once it said them.
    var newSessionGroups: [SessionGroup] {
        guard let store, let f = newSession else { return [] }
        if let host = f.host, let there = sessionGroupsThere(host) {
            guard store.controlDch.map({ DchCommand.isAtLeast($0.version, AgentIsland.groupRemoteMinimum) }) == true else { return [] }
            return there.filter { AgentIsland.passable($0.name) }
        }
        return AgentNewSession.groupChoices(store, remote: f.host != nil)
    }

    /// The picker: nil is Automatic. Off while a Start runs.
    func setNewSessionGroup(_ g: String?) {
        guard newSession != nil, newSession?.starting == nil, newSession?.group != g || newSession?.newGroup != nil else { return }
        newSession?.group = g
        newSession?.newGroup = nil
    }

    /// #3293: the picker's New group…: a name field beside it.
    func askNewSessionGroup() {
        guard remoteTakesNewGroup, newSession?.starting == nil, newSession?.newGroup == nil else { return }
        newSession?.group = nil
        newSession?.newGroup = ""
    }

    func setNewSessionNewGroup(_ s: String) {
        guard newSession?.starting == nil, newSession?.newGroup != nil else { return }
        newSession?.newGroup = s
    }

    /// What a Start sends as `--group`: the chosen group under the picker's gate (dch 1.196.0; #2085: 1.202.0 for a host), never a
    /// name dch would read as a flag. A group deleted since it was chosen still goes: dch's no_group says so (spawnText).
    var newSessionGroupArg: String? {
        guard let g = newSessionNewGroup ?? newSession?.group, AgentIsland.passable(g), let store,
              store.controlDch.map({ DchCommand.isAtLeast($0.version, newSession?.host == nil ? AgentIsland.groupSetMinimum : AgentIsland.groupRemoteMinimum) }) == true
        else { return nil }
        return g
    }

    // MARK: #1323 New session on another Mac

    /// The picker's hosts: every host the remote list or remote History names, sorted; none below dch 1.41.0 (no
    /// `--spawn host:name --cwd` there). Empty: no picker, this Mac only.
    var newSessionHosts: [String] {
        guard let v = store?.controlDch?.version, DchCommand.isAtLeast(v, AgentNewSession.remoteMinimum) else { return [] }
        return Set(remoteSessions.map(\.host) + remoteHistory.map(\.host)).sorted()
    }

    /// The picker's label: a host is outside text (OutsideText.shown); the form keeps it raw for argv.
    func newSessionHostLabel(_ host: String?) -> String {
        host.map(AgentSidebarRowView.hostLabel) ?? AgentNewSession.thisMac
    }

    /// The picker: the folder becomes that Mac's newest known folder (this Mac: the usual default).
    func setNewSessionHost(_ host: String?) {
        guard var f = newSession, f.starting == nil, f.host != host else { return }
        f.host = host
        f.folder = host.map { AgentNewSession.remoteRecents(host: $0, sessions: remoteSessions, history: remoteHistory).first ?? "" }
            ?? AgentNewSession.abbreviate(newSessionDefaultFolder, home: home)
        f.status = host == nil ? newSessionStart.note : nil   // #2536: back on this Mac the missing-fixed-folder note returns (as openNewSession)
        f.newGroup = nil
        newSession = f
        // #3293: a group the other Mac does not have is not carried over.
        if let g = f.group, case let there = newSessionGroups, !there.isEmpty, !there.contains(where: { $0.name == g }) { newSession?.group = nil }
    }

    /// #3344: a group of `host` got another name: the open form's choice of it follows. False: it had not chosen it.
    func carryChoice(_ old: String, to new: String, host: String) -> Bool {
        guard newSession?.host == host, newSession?.starting == nil, let g = newSession?.group,
              SessionGroup.nameKey(g) == SessionGroup.nameKey(old) else { return false }
        newSession?.group = new
        return true
    }

    /// The names taken on `host`: its listed sessions' and its History records'.
    private func remoteTaken(_ host: String) -> Set<String> {
        Set(remoteSessions.filter { $0.host == host }.map(\.name) + remoteHistory.filter { $0.host == host }.map(\.record.name))
    }

    /// The remote folder as typed, trimmed (no "~": the home there is not known here).
    private var newSessionFolder: String { (newSession?.folder ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The login shell the form's empty command runs: $SHELL here; /bin/zsh on another Mac (this $SHELL may not exist there).
    private var newSessionShell: String? { newSession?.host == nil ? shell : nil }

    /// The remote start: `dch --spawn host:name --cwd <path> -- <command>` on the verb seam (the island's runner, a call of
    /// its own, never the list's). False: nothing ran.
    /// #3293: with a prompt or a new group, AgentRemoteStart's. `byHand` false: an agent's start, which never sends a "!" text.
    private func spawnRemote(_ host: String, _ argv: [String], name: String, prompt: String = "", byHand: Bool = true) -> Bool {
        guard let store, case .ok(let dch) = store.verbGate("create") else { return false }   // #2803: a create
        func no(_ why: String) -> Bool { newSession?.status = why; return false }
        var asked: String?
        switch AgentRemoteStart.checked(prompt) {
        case .none: break
        case .refused(let why): return no(why)
        case .text(let t):
            guard byHand && !isUnseen || !AgentWindowDriver.isShell(t) else { return no(AgentRemoteStart.shellText) }
            asked = prompt
        }
        let images = AgentRemoteStart.pasted(in: asked ?? "", chips: newSession?.images.map(\.path) ?? [], dir: promptImagesDir)
        guard images.isEmpty || newSessionTakesImages else { return no(AgentRemoteStart.codexImagesText) }
        requests += 1
        let request = requests, key = AgentTerminalSpawn.remoteKey(host: host, name: name)
        let args = AgentNewSession.remoteArgs(host: host, name: name, cwd: newSessionFolder, command: argv, group: newSessionGroupArg)
        let unseen = isUnseen
        if asked != nil || newSessionNewGroup != nil {
            let job = AgentRemoteStart.Job(dch: dch, version: store.controlDch?.version ?? [], host: host, name: name, args: args,
                                           newGroup: newSessionNewGroup, prompt: asked, images: images,
                                           codex: AgentIsland.isInteractiveCodex(argv))
            guard startThere(job, key, request: request, raw: prompt) else { return no("\(name) is busy: try again") }
            if unseen { unseenThere.insert(key) }   // #3354
            newSession?.starting = key
            newSession?.request = request
            newSession?.status = nil
            return true
        }
        let drafts = farDrafts
        let started = remoteVerb(key, dch, args) { [weak self] res in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if AgentNewSession.remoteFailure(res, host: host, name: name) == nil { Self.dropOldDraft(key, drafts, self) }   // #3293
                    if unseen { self?.remoteUnseenSpawned(key, res) } else { self?.remoteSpawned(key, request: request, res) }
                }
            }
        }
        guard started else { newSession?.status = "\(name) is busy: try again"; return false }
        newSession?.starting = key
        newSession?.request = request
        newSession?.status = nil
        return true
    }

    /// dch's answer: a failure is the form's line, the form open again; success waits for the row (landSpawn), which is
    /// then selected and armed: the person's own Start.
    func remoteSpawned(_ key: AgentSessionKey, request: Int, _ res: DchActionResult) {
        guard newSession?.request == request, newSession?.starting == key else { return }   // closed or replaced meanwhile
        if let why = AgentNewSession.remoteFailure(res, host: String(key.dir.dropFirst()), name: key.name) {
            newSession?.starting = nil
            newSession?.status = why
            return
        }
        pendingSpawn = (key, now(), now())
        remotes.askAgain()
        refresh()
    }

    /// #3293: nothing was started: the form again with all it holds; closed meanwhile, the line under the list.
    func remoteStartRefused(_ key: AgentSessionKey, request: Int, _ why: String) {
        unseenThere.remove(key)
        if newSession?.request == request, newSession?.starting == key {
            newSession?.starting = nil
            newSession?.status = why
        } else if newSession == nil {
            sayOnDirLine(why)
        }
    }

    /// #3293: it runs, its prompt still on the way: from here as remoteSpawned's success.
    func remoteStartLanded(_ key: AgentSessionKey, request: Int, raw: String) {
        if newSession?.request == request, newSession?.starting == key {
            if !raw.isEmpty, raw == lastPrompt { lastPrompt = "" }
            pendingSpawn = (key, now(), now())
        }
        if unseenThere.remove(key) != nil { unseenStarts.append(UnseenStart(key: key, at: now(), asked: now())) }
        remotes.askAgain()
        refresh()
    }

    /// #3293: the prompt of a session that is not there to show it.
    func keepPrompt(_ raw: String, of key: AgentSessionKey, unknown: Bool) {
        if lastPrompt.isEmpty { lastPrompt = raw }
        sayOnDirLine("The first prompt of \(OutsideText.shown(key.name)) \(unknown ? "may not have arrived" : "did not arrive")"
                     + (lastPrompt == raw ? ": the next New session form has it" : ""))
    }

    /// #1731: the name Start uses: the typed one, trimmed. "" when none is typed: Start refuses (no generated name).
    var newSessionName: String {
        (newSession?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var newSessionErrors: (folder: String?, name: String?) {
        guard let f = newSession else { return (nil, nil) }
        if let host = f.host {
            return (AgentNewSession.remoteFolderError(newSessionFolder),
                    AgentNewSession.nameError(newSessionName, taken: remoteTaken(host), dir: island().spawnDir()))
        }
        return (AgentNewSession.folderError(AgentNewSession.expand(f.folder, home: home), exists: folderExists),
                AgentNewSession.nameError(newSessionName, taken: spawnTaken, dir: island().spawnDir()))
    }

    /// #847 D7.4: the argv that runs, `--name` included.
    var newSessionRuns: String {
        let argv = AgentIsland.naming(AgentNewSession.argv(newSession?.command ?? "", shell: newSessionShell),
                                    name: newSessionName.isEmpty ? "<name>" : newSessionName)
        return AgentIsland.shellLine(argv) + (AgentIsland.shellWords(newSession?.command ?? "").isEmpty ? " (your login shell)" : "")
    }

    var newSessionRecents: [String] {
        if let host = newSession?.host {
            return AgentNewSession.remoteRecents(host: host, sessions: remoteSessions, history: remoteHistory)
        }
        return AgentNewSession.recents(last: EngineSettings.current.agentWindowNewSessionFolder, history: store?.history ?? [], exists: folderExists)
    }

    /// The status slot: starting, else the gate's refusal, else the last failure or busy text.
    var newSessionStatus: String? {
        guard let f = newSession else { return nil }
        if let k = f.starting { return "Starting \(k.name)…" }
        if let why = store?.verbGate("create").refusal { return "Controls \(why)" }   // #2507
        return f.status
    }

    /// Every check, against the store as it is now.
    var canStartNewSession: Bool { !newSessionName.isEmpty && canStartNewShell }

    /// #1919: Start's checks without the Name's presence: New shell takes the folder's free name when none is typed.
    /// A typed name keeps its errors.
    var canStartNewShell: Bool {
        guard newSession?.starting == nil, (newSession?.pasting ?? 0) == 0, store?.verbGate("create").isOK == true else { return false }   // #1836, #2507
        if let host = newSession?.host, !newSessionHosts.contains(host) { return false }   // #1323: gone, or dch too old
        let e = newSessionErrors
        return e.folder == nil && e.name == nil && newSessionGroupError == nil   // #3293
    }

    /// Start or Return: nothing runs unless every check passes now. #1846 n132: `persist` false (an agent's start over the
    /// control channel) leaves the person's saved folder as it is. #1997: no Start saves the command (Settings does).
    @discardableResult
    func startNewSession(persist: Bool = true) -> Bool {
        guard let f = newSession, canStartNewSession else { return false }
        if let host = f.host {
            return spawnRemote(host, AgentNewSession.argv(f.command, shell: nil), name: newSessionName,
                               prompt: newSessionTakesPrompt ? f.prompt : "", byHand: persist)
        }
        // #847 D6.1: the prompt only for a Claude (#1992: or a Codex); it never joins the spawn's argv.
        return spawn(AgentNewSession.expand(f.folder, home: home), AgentNewSession.argv(f.command, shell: shell),
                     name: newSessionName, prompt: newSessionTakesPrompt ? f.prompt : "", persist: persist)
    }

    /// ⇧⌘N, [>_] and the form's New shell: the login shell. With the form open, in its folder and name;
    /// else at once in ⌘N's folder with its free name.
    @discardableResult
    func startShell() -> Bool {
        if !isUnseen { dropAwaitedRow() }   // #3296
        let argv = [AgentNewSession.loginShell(shell), "-l"]
        if let f = newSession {
            guard canStartNewShell, newSessionShellRefusal == nil else { return false }
            let dir = island().spawnDir(), typed = newSessionName
            if let host = f.host {
                let name = typed.isEmpty ? AgentNewSession.shellName(folder: newSessionFolder, taken: remoteTaken(host), dir: dir) : typed
                return spawnRemote(host, [AgentNewSession.loginShell(nil), "-l"], name: name)
            }
            let folder = AgentNewSession.expand(f.folder, home: home)   // #1919: empty Name: what ⇧⌘N would pick for it
            let name = typed.isEmpty ? AgentNewSession.shellName(folder: folder, taken: spawnTaken, dir: dir) : typed
            return spawn(folder, argv, name: name)
        }
        guard store?.verbGate("create").isOK == true else {   // #2507
            store?.verbGate("create").refusal.map { sayOnDirLine("Controls \($0)", until: .gate) }   // #887 (QA #747 INFO-3): Shift-Command-N says why
            return false
        }
        let pick = newSessionStart, folder = pick.folder   // #2526: the one folder rule
        if let note = pick.note { sayOnDirLine(note) }   // This folder is missing: the dir line says so (a failure replaces it)
        return spawn(folder, argv, name: AgentNewSession.shellName(folder: folder, taken: spawnTaken, dir: island().spawnDir()))
    }

    private func spawn(_ folder: String, _ argv: [String], name: String, prompt: String = "",
                       persist: Bool = true) -> Bool {
        requests += 1
        unlisted = nil
        let request = newSession == nil ? nil : requests, asked = now()   // nil: a quick shell, no form's
        let unseen = isUnseen
        guard let key = spawnSession(folder, argv, name, { [weak self] key, failure in
            if unseen { self?.unseenSpawned(key, failure, name: name, asked: asked, prompt: prompt, argv: argv); return }
            self?.spawned(key, failure, name: name, folder: folder, request: request, asked: asked,
                          prompt: prompt, codex: AgentIsland.isInteractiveCodex(argv), persist: persist)
        }) else {
            let why = spawnRefusal(name)
            // never dropped silently; #948 F2: a gate refusal goes when the gate opens, a name or busy one with the form
            if newSession != nil {
                newSession?.status = why
            } else {
                sayOnDirLine(why, until: store?.verbGate("create").isOK == false ? .gate : nil)
            }
            return false
        }
        claimed[name] = .infinity
        if isUnseen { return true }   // #2852: no pane shows it before its row is there (landUnseen)
        if newSession == nil { shellLoading = (layout.focused, key) }   // #2142: the click's own turn
        newSession?.starting = key
        newSession?.request = requests
        newSession?.status = nil
        if launchKey == key {   // #2058: its pane now, before dch answers, with the keys
            follow()
            terminal.focus()
        }
        return true
    }

    /// QA #736 INFO-3: why the island refused, re-checked in its own order: the gate, the name, then the runner.
    private func spawnRefusal(_ name: String) -> String {
        if let why = store?.verbGate("create").refusal ?? (store == nil ? "Agent Island is off" : nil) { return "Controls \(why)" }
        return AgentNewSession.nameError(name, taken: [], dir: island().spawnDir()) ?? "\(name) is busy: try again"
    }

    /// With no form open: the spawn dir's dir-wide line, which the window draws in its sidebar strip
    /// (AgentDirStatusStrip) and the island on its own line; the runner's failures land there too.
    /// #948 F2: the one rule for a line this window wrote there: it goes when its cause is gone (`until`: the gate opens,
    /// a session of that name lists; nil: never by itself) or the form opens, in the same fixed slot. A line the island
    /// or a later action wrote over it is not the window's any more and is left alone.
    func sayOnDirLine(_ text: String, until cause: DirLineCause? = nil) {
        guard let store else { return }
        let key = AgentSessionKey(dir: island().spawnDir(), name: "")
        dirLine = (key, text, cause)
        store.actions[key] = text
    }

    enum DirLineCause: Equatable { case gate, listed(String) }
    /// #948 F2: the window's own dir-wide line, while it is still the one up.
    private(set) var dirLine: (key: AgentSessionKey, text: String, cause: DirLineCause?)?

    func clearDirLine() {
        guard let l = dirLine else { return }
        dirLine = nil
        if store?.actions[l.key] == l.text { store?.actions[l.key] = nil }
    }

    /// #948 F2, on every visible refresh (the values as published): replaced or cleared, it is forgotten; its cause
    /// gone, cleared. The gate is the store's (on a publish of `sessions` alone, one publish late).
    private func expireDirLine(sessions: [AgentSession], actions: [AgentSessionKey: String]) {
        guard let l = dirLine else { return }
        guard actions[l.key] == l.text else { dirLine = nil; return }
        let gone = switch l.cause {
        case .gate?: store?.verbGate("create").isOK == true   // #2507: only New session and New shell say `.gate` lines
        case .listed(let name)?: sessions.contains { $0.key == AgentSessionKey(dir: l.key.dir, name: name) }
        case nil: false
        }
        // Never inside an `actions` publish (its value lands after this sink and would put the line back): the next one.
        guard gone, let store, store.actions == actions else { return }
        dirLine = nil
        store.actions[l.key] = nil
    }

    /// #948 F3: the History read after the deadline answered: a record of that name that started since the request
    /// (whole seconds: 1 s of slack) puts its end in the sentence, where the sentence still is.
    private func endUnlisted(_ history: [DchHistoryRecord]) {
        guard let u = unlisted,
              let r = history.first(where: { $0.key == u.key && !$0.end.isEmpty && $0.started >= u.asked - 1 }) else { return }
        unlisted = nil
        let end = r.end.hasPrefix("exit ") && Int(r.end.dropFirst(5)) != nil ? r.end : AgentIsland.endLabel(r.end)   // R948-n2: raw only for a number
        let plain = Self.notListedText(u.key.name), said = Self.notListedText(u.key.name, end: end)
        if newSession?.status == plain {
            newSession?.status = said
        } else if newSession == nil, let l = dirLine, l.text == Self.notListedText(u.key.name, command: false),
                  store?.actions[l.key] == l.text {   // #1096 4: the dir line is a quick shell's
            sayOnDirLine(Self.notListedText(u.key.name, end: end, command: false), until: l.cause)
        }
    }

    /// The runner's answer. Success keeps the folder (#1997: never the command, a form edit is for that form only),
    /// selects the session once its row shows (R2 F5: the form stays "Starting…" over the pane until then);
    /// failure re-enables the form with dch's line.
    /// QA #713 INFO-4: an answer touches the form only when it answers the open form's own request.
    private func spawned(_ key: AgentSessionKey?, _ failure: String?, name: String, folder: String,
                         request: Int?, asked: TimeInterval, prompt: String, codex: Bool, persist: Bool) {
        let mine = request != nil && newSession?.request == request && newSession?.starting != nil
        guard let key else {
            claimed[name] = nil
            if shellLoading != nil { shellLoading = nil }   // #2142: the pills again, the line below says why
            if mine {
                newSession?.starting = nil
                newSession?.status = failure
                follow()   // #2058: the form again over the pane, its line saying why
                newSessionFocus += 1
            }
            // #1313: no form open: the island wrote the same line; the window owns it, gone when the form opens or the name lists.
            else if newSession == nil, let failure { sayOnDirLine(failure, until: .listed(name)) }
            return
        }
        claimed[name] = now()
        if persist { Preferences.agentWindowNewSessionFolder = folder }
        if request != nil {
            guard mine else { return }   // closed or replaced meanwhile: the human moved on (no message)
            newSession?.starting = key   // R2 F5: the form stays "Starting…" over the pane until the row lands
            launchAnswered = key   // #2058: its pane's client may start
            terminal.launched(key)
            if !prompt.isEmpty, prompt == lastPrompt { lastPrompt = "" }   // #847 D2.4: this start took it (#1809: not another text)
        } else if newSession != nil {
            return   // a quick shell's answer under a form opened since: the form keeps the pane
        }
        pendingSpawn = (key, now(), asked)
        refresh()
        firstMessages(main: key, prompt: prompt, codex: codex)
    }

    /// #847 D3.7: sayFirst(main, prompt); a blank prompt skips the call. The text goes only through the seam, never into
    /// the spawn's argv.
    private func firstMessages(main: AgentSessionKey, prompt: String, codex: Bool) {
        if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { sayFirst(main, prompt, codex, nil) }
    }

    /// The pending spawn's row is there: Terminal (a reused name's Transcript choice dropped), selected, the keys in.
    /// #887 (QA #747 INFO-2): the row first, so a window shown again past the slack still lands a row already listed.
    private func landSpawn() {
        // #1096 1a: the row lists after the expiry: the form that still says so lands it (a second Start would make
        // a duplicate under the next free name).
        if let k = lateSpawn, let s = row(.live(k))?.session {
            lateSpawn = nil
            if newSession?.starting == nil, newSession?.status?.hasPrefix(Self.notListedText(k.name)) == true {
                // #1434 (R1096-s1): only the form as it was at the expiry (its status aside: History may add the end);
                // an edited one keeps its edits and the keys, and says the session started.
                var form = newSession
                form?.status = lateForm?.status
                if form == lateForm {
                    select(.live(s.key))   // a manual pick: the form closes
                    focusSelection()
                } else {
                    newSession?.status = Self.startedAfterAllText(k.name)
                }
            }
            lateForm = nil
        }
        guard let p = pendingSpawn else { return }
        // #1323: a remote start's row is in Other machines; selecting it is the person's pick, so it arms one attach.
        if p.key.dir.hasPrefix("@") {
            let id = AgentSidebar.RowID.remote(host: String(p.key.dir.dropFirst()), name: p.key.name)
            if row(id) != nil {
                select(id)
                focusSelection()
                return
            }
        }
        guard let s = row(.live(p.key))?.session else {
            guard !spawnSeen else {   // #1096 1c: listed while hidden, gone now: it ran and ended, it did start
                if newSession?.starting == p.key { cancelNewSession() }
                pendingSpawn = nil
                return
            }
            guard now() - p.at > Self.spawnSlack else { return }
            // QA #747 INFO-1: answered but never listed: the form stays, re-enabled, and says so; a quick shell, the dir line.
            pendingSpawn = nil
            let why = Self.notListedText(p.key.name, command: newSession != nil)   // no form: a quick shell
            if newSession?.starting == p.key {
                newSession?.starting = nil
                newSession?.status = why
                lateSpawn = p.key
                lateForm = newSession
                follow()   // #2058: the form again over the pane
            } else if newSession == nil {
                sayOnDirLine(why, until: .listed(p.key.name))
            }
            // #948 F3: one History read when the sentence is up; its records (a refresh) may name how the command ended.
            if newSession?.status == why || dirLine?.text == why {
                unlisted = (p.key, p.asked)
                island().refreshHistory()
            }
            return
        }
        if shellLoading?.key == p.key { terminal.loading = p.key }   // #2142: the loader stays until its first bytes
        pendingSpawn = nil
        select(.live(s.key))
        focusSelection()
    }

    // MARK: #2852 an agent start while the person types

    /// Inside `unseen` only: the New session form is filled and started, and nobody sees it.
    private(set) var isUnseen = false
    /// #3354: those of `unseen` on another Mac whose start with a first prompt has not ended.
    private var unseenThere: Set<AgentSessionKey> = []

    /// #2852: an agent starts a session while the person types in a page or a terminal of the window (ControlSessions.new). The
    /// form, and the started terminal under it, would cover the focused pane, the one they type in. So `body` fills and starts
    /// `form` (nil: opens one) without a pane, in one turn: no view is drawn meanwhile. A form of the person is back after it.
    func unseen<T>(_ form: AgentNewSessionForm? = nil, _ body: () throws -> T) rethrows -> T {
        let was = (newSession, isUnseen)
        (newSession, isUnseen) = (form, true)
        defer { (newSession, isUnseen) = was }
        return try body()
    }

    struct UnseenStart {
        let key: AgentSessionKey
        /// When dch answered, and when it was asked (#948 F3, as pendingSpawn's).
        let at, asked: TimeInterval
        /// #2857: the store listed it, so it did start, also when it is gone again before a refresh.
        var seen = false
    }

    /// The starts of `unseen` that dch answered and that are not listed yet. Apart from pendingSpawn: no pick or form of the
    /// person drops them, and they drop none of the person.
    private(set) var unseenStarts: [UnseenStart] = [] {
        didSet {
            guard unseenStarts.isEmpty || unseenStarts.count > oldValue.count else { return }
            unseenDeadline?.invalidate()
            unseenDeadline = unseenStarts.isEmpty || closed ? nil : scheduleDeadline(Self.spawnSlack + 0.5) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }
    private var unseenDeadline: Timer?

    private func unseenSpawned(_ key: AgentSessionKey?, _ failure: String?, name: String, asked: TimeInterval, prompt: String, argv: [String]) {
        guard let key else {
            claimed[name] = nil
            if let failure { sayOnDirLine(failure, until: .listed(name)) }
            return
        }
        claimed[name] = now()
        // Listed before dch answered: it can be gone at the next publish.
        let seen = store?.sessions.contains { $0.key == key } == true
        unseenStarts.append(UnseenStart(key: key, at: now(), asked: asked, seen: seen))
        refresh()
        firstMessages(main: key, prompt: prompt, codex: AgentIsland.isInteractiveCodex(argv))
    }

    private func remoteUnseenSpawned(_ key: AgentSessionKey, _ res: DchActionResult) {
        if let why = AgentNewSession.remoteFailure(res, host: String(key.dir.dropFirst()), name: key.name) { return sayOnDirLine(why) }
        unseenStarts.append(UnseenStart(key: key, at: now(), asked: now()))
        remotes.askAgain()
        refresh()
    }

    /// #2857: the panes landUnseen opened, the newest last. Kept for the life of the window: the person may come back to a layout.
    private var agentPanes: [(made: BesidePane, target: PaneTarget)] = []

    /// #2857: the pane the next agent start opens beside: the newest of agentPanes in this layout that still shows its session, so
    /// the pane the person types in is split once and not by every start. None (closed, another session put in it, another
    /// layout): the focused pane.
    private var agentHost: UUID {
        agentPanes.last { a in layout.panes.contains { $0.id == a.made.pane && $0.target?.identity == a.target.identity } }?.made.pane ?? layout.focused
    }

    /// Listed: a new pane beside `agentHost`. The focused pane keeps the focus and the keyboard, also when the person types elsewhere
    /// by now. No place for a pane (openPane refuses, or #2861 the drawer's field would go): the session is in the sidebar only.
    private func landUnseen() {
        func id(_ k: AgentSessionKey) -> AgentSidebar.RowID {
            AgentTerminalSpawn.remoteHost(k).map { .remote(host: $0, name: k.name) } ?? .live(k)
        }
        let t = now()
        func isOver(_ s: UnseenStart) -> Bool { row(id(s.key)) != nil || s.seen || t - s.at > Self.spawnSlack }
        let over = unseenStarts.filter(isOver)
        guard !over.isEmpty else { return }
        unseenStarts.removeAll(where: isOver)   // first: what follows can refresh
        for s in over {
            if row(id(s.key)) != nil {
                let new = target(id(s.key))
                if !secondPaneEndsTyping, case let .success(made?) = openPane(new, beside: agentHost) { agentPanes.append((made, new)) }
            } else if !s.seen {   // #2857: seen and gone: it ran and ended
                sayOnDirLine(Self.notListedText(s.key.name, command: false), until: .listed(s.key.name))
                // As landSpawn: the History may name how it ended. An open form's own sentence keeps its place.
                if newSession == nil, AgentTerminalSpawn.remoteHost(s.key) == nil {
                    unlisted = (s.key, s.asked)
                    island().refreshHistory()
                }
            }
        }
    }

    // MARK: #829 Restart agent, Stop, Kill (ask, then act)

    /// #1289 (G5): a PR chip's way out; tests replace it (the island's seam opens nothing under XCTest).
    var openURL: @MainActor (URL) -> Void = { AgentIsland.openURL($0) }

    /// #1289 (G5): an allowlisted chip opens its URL; a chip with none opens nothing.
    func openPR(_ chip: AgentIsland.PRChip) {
        guard let url = chip.url else { return }
        openURL(url)
    }

    /// #1289 (G2/G8): Cmd-Backspace on the selected row only asks: Stop on a live session, Remove on a History record (the
    /// strip; confirm re-checks the gate and says why it runs nothing). No row selected: nothing.
    func askStopOrRemove() {
        guard let row = selectedRow else { return }
        if let s = row.session { ask(.stop, s) } else if let r = row.remote { ask(.stop, far: r) } else if let r = row.record { act(.remove, r) }
    }

    /// #2264: a key on the focused pane's History card runs its pill as a click does (actInPane), Remove answered at once
    /// (no question). A pill that is off (a closed gate, Remove on a pinned record): nothing, the key taken. Not a History
    /// card, a question open, the form: false, the key goes on.
    @discardableResult func runShownRecordPill(_ verb: AgentWindowVerb) -> Bool {
        guard confirming == nil, newSession == nil, let store, let row = selectedRow, row.session == nil,
              let r = row.record else { return false }
        guard AgentWindowControls.notRun(AgentWindowControls.historyMenu(r, store: store), verb, absent: "") == nil else { return true }
        actInPane(verb, r)
        if verb == .remove { confirm(true) }
        return true
    }

    /// #2545: the card keys on the focused EMPTY pane (AgentDetailView's last branch, AgentPanePlaceholder.emptyCard):
    /// Return (keypad Enter) is its New shell pill, Shift-Return its New session pill, the pill's own path (focusPane, then
    /// startShell or openNewSession). Its pills off (the create gate closed) or hidden under the #2142 loader: nothing
    /// starts, the key taken (as a click on an off pill). Another card key (Backspace), the form, a session, a record or
    /// a 4.2 placeholder in the pane: false, the key goes on. The route (paneRoute) already left the sidebar's Return, a
    /// text field's and the terminal's, a repeat and any Command, Option or Control chord out; the confirm card's comes first.
    @discardableResult func runEmptyPaneKey(_ verb: AgentWindowVerb) -> Bool {
        let shell: Bool
        switch verb {
        case .resume: shell = true
        case .resumeNoMessage: shell = false
        default: return false
        }
        guard webOwner(layout.focused) == nil else { return false }   // #2848: no key starts a shell over a browser pane
        guard newSession == nil, selectedRow == nil, AgentPanePlaceholder.title(content) == nil else { return false }
        guard shellLoading?.pane != layout.focused, store?.verbGate("create").isOK == true else { return true }
        focusPane(layout.focused)
        if shell { startShell() } else { openNewSession() }
        return true
    }

    /// #1469: a Model or Effort item, on the store's row for `s` now (gone: nothing); every notice on that row's line.
    func switchSession(_ c: AgentModelSwitch.Command, _ s: AgentSession) {
        guard let live = store?.sessions.first(where: { $0.key == s.key }) else { return }
        let key = s.key
        interaction.switchTo(c, live) { [weak self] text in self?.refusal = AgentWindowRefusal(id: .live(key), text: text) }
    }

    /// A header "⋯" or row context-menu item: selects the row first (R6), then asks.
    func ask(_ verb: AgentWindowVerb, _ s: AgentSession) {
        if ended?.row.id == .live(s.key) { return }   // QA #668 F1, 4.4 (d): it ended, nothing to ask
        select(.live(s.key))
        refusal = nil
        renameEdit = nil
        if case .switchTo(let c) = verb { return switchSession(c, s) }
        // #2452: Pin in History acts at once, as a History row's Pin does.
        if verb == .pin { confirming = nil; return pinLive(s) }
        // G4: Rename edits the title in place and asks nothing; only a session still listed live.
        if verb == .rename {
            confirming = nil
            // QA #693 INFO-3: prefilled from the store, which holds a rename's alias before the poller lists it.
            if let live = store?.sessions.first(where: { $0.key == s.key }) {
                renameEdit = AgentRenameEdit(key: s.key, text: live.alias)
                dropPendingFocus()   // QA #694 INFO-2: the field has the keys
            }
            return
        }
        confirming = AgentWindowConfirm(verb: verb, key: s.key)
    }

    /// G4: the title field's end, for the edit it was opened with. An edit that is not the open one (a
    /// replaced field's late end, on another row or this one) changes nothing. `text` nil: Esc or the focus left, nothing
    /// runs. Else Return: the session is re-read by key (gone: nothing) and the controller runs `dch -m`
    /// unless the text is its alias already. An empty text clears the alias.
    /// #853 (QA #693 INFO-4): a Return the controller refused while another job runs on the row keeps
    /// the field open with the text, and the row's line says why over the running text ("Restarting…",
    /// which store.actions keeps for the input lock) until that text goes (refresh). True: the edit goes on.
    @discardableResult
    func endRename(_ edit: AgentRenameEdit, _ text: String?) -> Bool {
        guard renameEdit === edit else { return false }   // #853 r2: a replaced edit's late end, even on the same row
        let key = edit.key
        refusal = nil
        if Self.isFar(key) { return endFarRename(edit, text) }
        guard let text, let s = store?.sessions.first(where: { $0.key == key }),
              AgentIsland.renameArgs(s.name, text, current: s.alias) != nil else { renameEdit = nil; return false }
        // Past the checks above, a rename not run with a control dch (#2495 r2b: or a dch shim, which the controller's
        // rename runs as `rename NAME -- ALIAS`) there is a busy row.
        guard !renameSession(s, text), store?.controlDch != nil || store?.shim != nil else { renameEdit = nil; return false }
        edit.text = text
        refusal = AgentWindowRefusal(id: .live(key), text: AgentIsland.renameBusyText)
        return true
    }

    /// #3283: `ask` for a session of another Mac: Rename opens the title; Restart, Stop and End ask. Its row is selected, never
    /// attached (that takes the session from the device that has it).
    func ask(_ verb: AgentWindowVerb, far r: AgentSidebar.Remote) {
        let key = AgentSidebar.key(r), id = Self.liveRow(key)
        guard row(id) != nil else { return }   // it left the list while its menu was open
        if selection != id { select(id, arms: false) }
        refusal = nil
        renameEdit = nil
        confirming = nil
        guard let now = farNow(key) else {
            refusal = AgentWindowRefusal(id: id, text: AgentRemoteActions.goneText(key))
            return
        }
        switch verb {
        case .rename:
            renameEdit = AgentRenameEdit(key: key, text: OutsideText.shown(now.alias))
            dropPendingFocus()   // the field has the keys
        case .restart, .stop, .kill: confirming = AgentWindowConfirm(verb: verb, key: key)
        case .pin: refusal = runFar(.pin, now).map { AgentWindowRefusal(id: id, text: $0) }   // #3289: at once, as here
        case .switchTo(let c): switchFar(c, now)   // #3345
        case .resume, .resumeNoMessage, .remove: break
        }
    }

    /// #3283: endRename for a session of another Mac; what refuses keeps the field open with the text and says why.
    private func endFarRename(_ edit: AgentRenameEdit, _ text: String?) -> Bool {
        guard let text, let r = farNow(edit.key),
              AgentIsland.renameArgs(r.name, text, current: OutsideText.shown(r.alias)) != nil,
              let why = runFar(.rename, r, alias: text) else { renameEdit = nil; return false }
        edit.text = text
        refusal = AgentWindowRefusal(id: Self.liveRow(edit.key), text: why)
        return true
    }

    /// #829 G6-G8: a History row's context menu or detail button: selects the row first (R6).
    /// Resume, Resume (no message) and Pin/Unpin act at once (the island does not ask); Remove asks.
    func act(_ verb: AgentWindowVerb, _ r: DchHistoryRecord) {
        if Self.isRemote(r) { return actFar(verb, r) }   // #3289
        select(.history(r.id))
        refusal = nil
        resumeStarted = true
        switch verb {
        case .resume: resume(r)
        case .resumeNoMessage: resumeNoMessage(r)
        case .pin: pinRecord(r)
        case .remove: confirming = AgentWindowConfirm(verb: .remove, key: r.id)
        case .restart, .stop, .kill, .rename, .switchTo: break
        }
    }

    /// #1924: the pane History card's verbs. Its Resume and Resume (no message) also follow the session they start: once
    /// it lists, this pane shows it with the keys in its terminal (landResume). The sidebar's menu calls act() alone.
    /// Not armed: a closed gate (nothing runs). #3289: another Mac's record too: this click attaches the session it starts.
    func actInPane(_ verb: AgentWindowVerb, _ r: DchHistoryRecord) {
        act(verb, r)
        guard verb == .resume || verb == .resumeNoMessage, let store,
              (verb == .resume ? store.resumeGate : store.reviveNoMessageGate).isOK else { return }
        guard resumeStarted, refusalText(.history(r.id)) == nil else { return }   // #1935: refused or busy: nothing to follow
        resumeTurn += 1
        if Self.isRemote(r) {   // #3289: its name is the one dch answers with (farResumed)
            pendingResume = (r.key, layout.focused, focusedTarget, r.id, false, resumeTurn)
            return
        }
        // The island's name for it: a live name revives under the first free <name>-N.
        let live = Set(store.sessions.filter { $0.key.dir == r.key.dir }.map(\.name))
        let records = Set(store.history.filter { $0.key.dir == r.key.dir && $0.key != r.key }.map(\.name))
        let name = AgentIsland.reviveAs(r, live: live, records: records) ?? r.name
        pendingResume = (AgentSessionKey(dir: r.key.dir, name: name), layout.focused, focusedTarget, r.id, true, resumeTurn)
    }

    /// #1924: the card's resume waiting for its session to list; the pane and the target (the record) it was asked from.
    /// Dropped when the person moves on: a manual pick, a sidebar mouse-down (dropPendingFocus), a key typed, the window
    /// no longer key (dropPendingResume), a hidden or closed window; at the landing, another target in the focused pane
    /// (another pane focused, another layout, any pick: a layout never shows one target in two panes).
    private(set) var pendingResume: (key: AgentSessionKey, pane: UUID, target: PaneTarget?, record: AgentSessionKey,
                                     answered: Bool, turn: Int)?
    private var resumeTurn = 0

    func dropPendingResume() { pendingResume = nil }

    /// #3289: the other Mac's dch said how the Resume of record `id` ended. Resumed: the follow waits for `name` to list,
    /// as long as a notice waits for its row. Not resumed: nothing to follow.
    func farResumed(_ id: AgentSessionKey, as name: String?) {
        guard var p = pendingResume, p.record == id, !p.answered else { return }
        guard let name else { pendingResume = nil; return }
        p.key = AgentSessionKey(dir: id.dir, name: name)
        p.answered = true
        pendingResume = p
        remoteAfter(Self.awaitRowFor) { [weak self] in
            if self?.pendingResume?.turn == p.turn { self?.pendingResume = nil }
        }
    }

    /// A key typed in the window: neither a resumed session (#1924) nor a row that lists later (#3296) takes the keyboard.
    func typed() {
        dropPendingResume()
        dropAwaitedRow()
    }

    /// #1924: the resumed session listed: into the pane it was asked from (choose: the pane takes it and the keys; a
    /// .session pane that resolves to it already only takes the keys), once, and only if that pane still holds the target
    /// it was asked on.
    private func landResume() {
        guard let p = pendingResume, p.answered else { return }
        let id = Self.liveRow(p.key)
        guard let listed = row(id), listed.session != nil || listed.remote?.stale == false else { return }
        pendingResume = nil
        guard p.target == focusedTarget else { return }   // moved on
        // The exact target: a pane holding the record has the session's identity too (PaneTarget.identity: the name).
        guard focusedTarget == target(id) else { return choose(id, into: p.pane) }
        if listed.remote != nil {   // #3289: the click on Resume is the pick that arms this one attach
            terminal.arm(AgentTerminalSpawn.remoteKey(host: String(p.key.dir.dropFirst()), name: p.key.name))
            follow()
        }
        focusSelection()
    }

    /// #1324: a record from another machine (its dir is "@" + host; a socket dir is an absolute path).
    nonisolated static func isRemote(_ r: DchHistoryRecord) -> Bool { r.key.dir.hasPrefix("@") }

    /// #1324 (b): `dch --host <h> --revive <file>.json --json` (`--as` a free name when the name runs on that host), the
    /// unambiguous form: `--revive host:name` would revive a local record of that exact name (README.md:3346-3360 at
    /// v1.74.0). Never `--all`. Its text is the island's: resumingText, then rowText; the resumed session shows in
    /// "Other machines" on the next list, never attached or selected by this.
    /// #3289: `noMessage`: Resume (no message), on its local gate. False: nothing ran.
    /// #3354: `then`: how it ended, once.
    /// #3669: `launch`: `--model` and `--effort` last, never beside `--as` or `--no-message` (a host server takes no other form).
    @discardableResult
    func resumeRemote(_ r: DchHistoryRecord, noMessage: Bool = false, launch: AgentIsland.ClaudeLaunch = .init(), then: (@MainActor @Sendable (ControlFar.Resumed) -> Void)? = nil) -> Bool {
        guard Self.isRemote(r), let store, case .ok(let dch) = noMessage ? store.reviveNoMessageGate : store.resumeGate
        else { return false }
        guard launch.args.isEmpty || (!noMessage && store.launchFarGate.isOK && !remoteNameTaken(r)) else { return false }
        let host = String(r.key.dir.dropFirst()), key = r.id, name = r.name
        let live = Set(remoteSessions.filter { $0.host == host }.map(\.name))
        let records = Set(remoteHistory.filter { $0.host == host && $0.record.key != r.key }.map(\.record.name))
        let arg = r.recordArg(exact: true, taken: live.union(records))   // #1340: the argument reviveArgs passes
        guard AgentSidebar.remoteOK(host), let args = AgentIsland.reviveArgs(r, live: live, records: records, noMessage: noMessage, exact: true, launch: launch)
        else { return false }
        let started = remoteVerb(key, dch, ["--host", host] + args) { [weak self] res in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let end = self?.remoteResumed(key, name: name, arg: arg, res, noMessage: noMessage, launched: !launch.args.isEmpty)
                    then?(end ?? .init(text: "Agent Sessions was closed"))
                }
            }
        }
        guard started else { return false }   // busy: nothing ran, nothing shown (the island's rule)
        remoteResumeText[key] = AgentIsland.resumingText
        refresh()
        return true
    }

    /// #3669: a session of its name runs on its Mac, so it comes back under another (`--as`).
    func remoteNameTaken(_ r: DchHistoryRecord) -> Bool {
        let host = String(r.key.dir.dropFirst())
        return AgentIsland.reviveAs(r, live: Set(remoteSessions.filter { $0.host == host }.map(\.name)), records: []) != nil
    }

    /// #1324 (c): the result in the island's words; then the list and History are read again at once.
    @discardableResult
    func remoteResumed(_ key: AgentSessionKey, name: String, arg: String, _ res: DchActionResult, noMessage: Bool = false, launched: Bool = false) -> ControlFar.Resumed {
        let named = DchControlOps.renamed(res, arg, to: name)
        // #3669: an older dch or Prosper there; nothing was sent
        let old = launched && res.status == 6 && !res.stopped && res.dchLine?.contains("does not support --revive --model and --effort") == true
        let mac = AgentSidebar.shortHost(String(key.dir.dropFirst()))
        let text = old ? "Not resumed: Prosper or dch on \(mac) is too old"
            : launched && res.status == 7 && !res.stopped ? "\(mac) did not answer: it is not known whether it resumed. Look at it there."
            : AgentIsland.rowText(named, name: name, noMessage ? .resumeNoMessage : .resume)
        remoteResumeText[key] = OutsideText.shown(text)   // R1330-s1: the other machine's text
        let up = text.hasPrefix("Resumed"), other = up ? AgentRemoteActions.resumedName(named) : nil
        farResumed(key, as: other)   // #3289
        remotes.askAgain(history: true)
        refresh()
        return .init(name: up ? other ?? name : nil, text: text)
    }

    /// The asked session as it is now (nil: it ended).
    var confirmingSession: AgentSession? {
        confirming.flatMap { c in c.verb == .remove ? nil : store?.sessions.first { $0.key == c.key } }
    }


    /// The asked History record as it is now (nil: it went).
    var confirmingRecord: DchHistoryRecord? {
        confirming.flatMap { c in
            if let far = c.far { return farRecordNow(far)?.record }   // #3289
            return c.verb == .remove ? store?.history.first { $0.id == c.key } : nil
        }
    }

    /// R5: the open question's text, re-read from the store each draw (a gone session or record: none, no card).
    var confirmQuestion: String? {
        guard let c = confirming else { return nil }
        return confirmingSession.map { AgentWindowControls.question(c.verb, $0) }
            ?? confirmingRecord.map { r in
                guard Self.isRemote(r) else { return AgentWindowControls.removeQuestion(r, in: store?.history ?? []) }
                let mac = row(.history(r.id))?.hostName ?? AgentSidebar.shortHost(String(r.key.dir.dropFirst()))
                return AgentRemoteActions.removeQuestion(r, mac: mac)   // #3289
            }
            ?? confirmingFar.map { r in   // #3283
                AgentRemoteActions.question(c.verb, r, mac: row(Self.liveRow(c.key))?.hostName ?? AgentSidebar.shortHost(r.host))
            }
    }

    /// #1930: the pane the confirmation card sits over: among `shown` (tiling order), the first whose content is the
    /// asked session or record, else the focused pane.
    func confirmPane(among shown: [UUID]) -> UUID {
        guard let c = confirming else { return layout.focused }
        let row: AgentSidebar.RowID = c.verb == .remove ? .history(c.key) : .live(c.key)
        return Self.confirmPane(row, focused: layout.focused, panes: shown.map { ($0, runtimes[$0]?.content) })
    }

    nonisolated static func confirmPane(_ row: AgentSidebar.RowID, focused: UUID, panes: [(UUID, PaneContent?)]) -> UUID {
        panes.first { resolvedRow($0.1) == row }?.0 ?? focused
    }

    /// The strip's answer. The session (or record) is re-resolved by key now: gone, nothing runs;
    /// QA #665 INFO-6: its gate closed since the question, nothing runs and the row says why.
    func confirm(_ yes: Bool) {
        guard let c = confirming, let store else { confirming = nil; return }
        let s = confirmingSession, r = confirmingRecord, far = confirmingFar
        confirming = nil
        guard yes else { return }
        if let asked = c.far { return removeFar(r ?? asked) }   // #3289: checks anew and says why not
        if Self.isFar(c.key) {   // #3283
            guard let far else { return sayOnDirLine(AgentRemoteActions.goneText(c.key)) }
            if let why = runFar(c.verb, far) { refusal = AgentWindowRefusal(id: Self.liveRow(c.key), text: why) }
            return
        }
        if let r {
            if let why = AgentWindowControls.notRun(AgentWindowControls.historyMenu(r, store: store), .remove,
                                                    absent: AgentWindowControls.historyOff(.remove, r, store: store)) {
                refusal = AgentWindowRefusal(id: .history(r.id), text: why)
                return
            }
            willRemove(r)
            removeRecord(r)
            return
        }
        guard let s else { return }
        if let why = AgentWindowControls.notRun(AgentWindowControls.menu(s, store: store), c.verb) {
            refusal = AgentWindowRefusal(id: .live(s.key), text: why)
            return
        }
        switch c.verb {
        case .restart: _ = restartSession(s, .init())
        case .stop: _ = stopSession(s)   // #831 B1: the pane goes Ended, then its record by resolve (4.5)
        case .kill: _ = killSession(s)
        case .resume, .resumeNoMessage, .pin, .remove, .rename, .switchTo: break
        }
    }

    /// #1929: the panes on record `r` close once it left the list.
    private func willRemove(_ r: DchHistoryRecord) {
        removing = r.id
        removingPanes = layout.panes.filter { Self.resolvedRow(resolvedContent(of: $0.id, $0.target)) == .history(r.id) }
    }

    /// #3289: the History verbs of a record of another Mac, checked anew: `r` is what the menu was opened on.
    private func actFar(_ verb: AgentWindowVerb, _ r: DchHistoryRecord) {
        resumeStarted = false
        guard farRecordNow(r) != nil, row(.history(r.id)) != nil else {
            return sayOnDirLine(AgentRemoteActions.goneText(r.key))
        }
        select(.history(r.id))
        refusal = nil
        switch verb {
        case .resume, .resumeNoMessage: resumeStarted = resumeRemote(r, noMessage: verb == .resumeNoMessage)
        case .pin: editFar(.pin, r)
        case .remove: confirming = AgentWindowConfirm(verb: .remove, key: r.id, far: r)
        case .restart, .stop, .kill, .rename, .switchTo: break
        }
    }

    private func removeFar(_ r: DchHistoryRecord) {
        if editFar(.remove, r) { willRemove(r) }
    }

    /// #3289: Pin, Unpin or Remove of `r` on its own Mac, this one record file. False: nothing ran, and its row says why.
    @discardableResult
    private func editFar(_ verb: AgentWindowVerb, _ r: DchHistoryRecord) -> Bool {
        let id = r.id, call: AgentRemoteActions.RecordCall
        switch recordCall(verb, r) {
        case .success(let c): call = c
        case .failure(let why):
            if row(.history(id)) == nil { sayOnDirLine(why.text) } else { refusal = AgentWindowRefusal(id: .history(id), text: why.text) }
            return false
        }
        let started = remoteVerb(id, call.dch, call.args) { [weak self] res in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.farEdited(id, name: r.name, call.verb, res) } }
        }
        guard started else {
            refusal = AgentWindowRefusal(id: .history(id), text: AgentRemoteActions.busyText(call.verb))
            return false
        }
        if remoteResumeText[id] != nil { remoteResumeText[id] = nil }   // what an earlier one said
        refresh()
        return true
    }

    /// The end of an `editFar`: only a failure has a word, as here; then the list and History are asked anew.
    private func farEdited(_ id: AgentSessionKey, name: String, _ verb: AgentIsland.Verb, _ res: DchActionResult) {
        guard !closed else { return }
        if let why = AgentIsland.editFailure(res, name: name, verb) {
            remoteResumeText[id] = OutsideText.shown(why)
            if removing == id { (removing, removingPanes) = (nil, []) }
        }
        if let r = refusal, r.id == .history(id), r.text == AgentRemoteActions.busyText(verb) { refusal = nil }
        remotes.askAgain(history: true)
        refresh()
    }

    /// The refusal for the row `id`, if any.
    func refusalText(_ id: AgentSidebar.RowID) -> String? { refusal?.id == id ? refusal?.text : nil }

    func setVisible(_ v: Bool) {
        guard !closed, v != visible else { return }
        visible = v
        onVisible(v)
        if !v { remotes.unwant(.window); pendingResume = nil }   // #1555: none while hidden (close hides first); #1924
        clock?.invalidate()
        clock = nil
        if v {
            remotes.paceAnew()   // #1634: a showing lists at dch's own pace again
            let t = Self.makeAgeClock(ageInterval) { [weak self] in self?.refresh() }
            // R1115-1: common modes, so the ages keep ticking while a scroll or a drag is tracking.
            RunLoop.main.add(t, forMode: .common)
            clock = t
            refresh()
        }
        follow()
        map?.setShown(v)   // #2905: after the refresh, so a map seen again reads for the sessions of now
        // #2375: shown again: the drawer's session is current again; its ready clock and a cancelled open's re-read start
        // now, not at the poller's next 1 s tick (a hidden window's switch and return tells no change)
        // #2376 (QA v1187 n1): every open drawer, not only the focused pane's (the drawer may sit on another pane)
        if v { for p in XrayPanels.shared.open.values { p.tick() } }
        for p in XrayPanels.shared.open.values where p.target.host != nil { p.farList.turned() }   // #3291
    }

    /// #1632: the age clock, built but not scheduled (a row reads its tolerance without arming it). Ages show to the
    /// minute, so a 10 % slack lets macOS coalesce the wakeup.
    static func makeAgeClock(_ every: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let t = Timer(timeInterval: every, repeats: true) { _ in MainActor.assumeIsolated { fire() } }
        t.tolerance = every / 10
        return t
    }

    /// The window closed: stop everything for good.
    func close() {
        guard !closed else { return }
        closeStats()   // #2303: its call stops with the window
        closeMap()   // #2905: and the map's reader
        letGoOfCleanup()   // #2965: and a look under way
        dragEnded()   // R900-5a-1: a drag under way is saved once and the terminal's hold released, before saves stop
        setVisible(false)
        closed = true
        pendingSpawn = nil   // its deadline timer goes with it
        remotes.leave(self, as: .window)   // #3284: nothing more is told to this one
        dropAwaitedRow()   // #3296: and its line
        farActions.close()   // #3283: dch goes on; its answer is nobody's
        farGroupEdits.close()   // #3344: the same
        remoteStarts.values.forEach { $0.stop() }   // #3293: images on their way stop; a start goes on, its draft is kept
        unseenStarts = []
        subscription = nil
        // 11.2 "window closed: runtime freed": every pane's model stopped, then released (no pane model outlives this).
        for r in runtimes.values { r.transcript.stop(); r.terminal?.attach(nil) }
        runtimes = [:]
        restPending = [:]
        rebind()   // closed: the sinks go
        interaction.follow(nil)
        terminal.attach(nil)
    }

    /// 11.2 per pane runtime: a shown `.live` pane of a visible window runs; an Ended pane keeps its blocks suspended
    /// (4.4 (c): no IO, shown or not, hidden or not); anything else is stopped (a pane not shown holds no blocks
    /// unless Ended). Every stop and suspend comes before any start; the focused pane starts first.
    /// #900 B2 step 2 (R1193-5, 11.2, 7.4): with the split gate on, a `.live` pane of a visible window that is in the
    /// layout but not shown (zoomed away, too-small hidden) is suspended, not stopped: blocks and offset kept, one
    /// catch-up poll when shown again. A pane that left the layout was already stopped by syncRuntimes.
    /// #822: the terminal attaches to a visible, focused, live session in Terminal mode and detaches on anything else.
    /// The pane's transcript model still runs behind the terminal: the header's cwd and todos come from it.
    /// #847 D2.3, #1471 b: a first message the island could not send shows as the pane's notice (Terminal has no input
    /// box to seed). selectedOnly: only while `key` is the focused pane's live session of a visible window (follow()'s).
    private func showUnsentFirst(_ key: AgentSessionKey, selectedOnly: Bool) {
        if selectedOnly {
            guard visible, !closed, let f = focusedRuntime, f.ended == nil, case .live(let s)? = f.content, s.key == key else { return }
        }
        if interaction.controller?.dropOldUnsentFirst(key) == true, unsentFirst?.key == key { unsentFirst = nil }   // #3384
        if let t = interaction.controller?.unsentFirst[key], unsentFirst != UnsentFirst(key: key, text: t) {
            unsentFirst = UnsentFirst(key: key, text: t)
        }
    }

    /// #3293: the same for the focused session of another Mac.
    func showFarDraft(_ key: AgentSessionKey) {
        guard visible, !closed, newSession == nil, focusedRemote.map(AgentSidebar.key) == key, let d = farDrafts[key] else { return }
        let u = UnsentFirst(key: key, text: d.text, unknown: d.unknown)
        if unsentFirst != u { unsentFirst = u }
    }

    /// #3360: the drafts of sessions their Macs no longer list (#3384: in two lists), with their notice. A Mac that does not
    /// answer ended nothing, nor does a list that nobody keeps up now.
    func dropEndedFarDrafts() {
        guard remotes.speaks else { return }
        let over = farDrafts.took(list: remotes.listsTaken, row: { k in
            remotes.listsNow(k) ? remotes.remoteSessions.first { AgentSidebar.key($0) == k } : nil
        }) { remotes.answers(String($0.dir.dropFirst())) == true }
        if let u = unsentFirst, over.contains(u.key) { unsentFirst = nil }
    }

    /// #3293: a session of this name was started on another Mac: the draft of the one before it goes, and its notice where it is
    /// drawn, also with the form closed or the window gone meanwhile.
    static func dropOldDraft(_ key: AgentSessionKey, _ drafts: AgentRemoteStart.Drafts, _ model: AgentWindowModel?) {
        drafts[key] = nil
        if model?.unsentFirst?.key == key { model?.unsentFirst = nil }
    }

    /// The notice's Dismiss: the notice goes and the island forgets the message.
    func dismissUnsentFirst() {
        guard let u = unsentFirst else { return }
        interaction.controller?.dropUnsentFirst(u.key)
        farDrafts[u.key] = nil   // #3293
        unsentFirst = nil
    }

    /// The notice's Copy: the whole raw text (newlines kept), to the app's pasteboard (tests hand in `put`).
    func copyUnsentFirst(_ put: ((String) -> Void)? = nil) {
        guard let t = unsentFirst?.text else { return }
        if let put { put(t) } else { Pasteboard.general.clearContents(); Pasteboard.general.setString(t, forType: .string) }
    }

    /// R1471b-m1: Send acts only when the focused terminal is live and attached to the notice's session (input() drops
    /// bytes with no client, and Send then forgets the text). Otherwise the notice and the record stay.
    var canSendUnsentFirst: Bool {
        guard let u = unsentFirst else { return false }
        return terminal.phase == .live && terminal.key == u.key
    }

    /// The notice's Send: the whole text as one bracketed paste, sanitized as the terminal's own paste, no Return (the
    /// person reads it in the prompt and sends it). Then as Dismiss. `write` is the focused terminal's input (tests: a recorder).
    func sendUnsentFirst(_ write: (([UInt8]) -> Void)? = nil) {
        guard canSendUnsentFirst, let t = unsentFirst?.text else { return }
        let bytes = Self.bracketedPaste(t)
        if let write { write(bytes) } else { terminal.input(bytes) }
        dismissUnsentFirst()
    }

    nonisolated static func bracketedPaste(_ text: String) -> [UInt8] {
        Array(("\u{1B}[200~" + AgentTerminalController.pasteText(text) + "\u{1B}[201~").utf8)
    }

    /// #2500: `xray` false: the caller tells the X-ray drawer itself, right after (select, so its step is timed on its own).
    private func follow(xray: Bool = true) {
        guard !closed else { return }
        defer { if xray { noteXrayShown() } }   // #2092: every change of focus, session or form ends here
        let shown = visible ? shownPanes : []
        let keep = visible && AgentPaneLayout.splitsEnabled   // hidden or the gate off: stopped as before
        for r in runtimes.values {
            if r.ended != nil {
                r.transcript.suspend()
            } else if keep, !shown.contains(r.pane), Self.isLive(r.content) {
                r.transcript.suspend()
            } else if !shown.contains(r.pane) || !Self.isLive(r.content) {
                if r.transcript.running || r.transcript.suspended { r.transcript.stop() }
            }
        }
        for id in Self.focusedFirst(layout) where shown.contains(id) {
            guard let r = runtimes[id], r.ended == nil, case .live(let s)? = r.content else { continue }
            r.transcript.update(AgentSidebar.source(s))
            r.transcript.start()
        }
        rebind()
        if AgentPaneLayout.splitsEnabled { followUnfocusedTerminals(shown) }
        // #836 (b): a listed remote row attaches its terminal; no transcript, input box, hook or plan lookup for it.
        // #1330 (R836-q1): only when armed; a show, a restore, a re-list or the form closing shows the Attach card.
        if visible, newSession == nil, let r = focusedRemote {
            interaction.follow(nil)
            let k = AgentTerminalSpawn.remoteKey(host: r.host, name: r.name)
            if terminal.armed == k { terminal.attach(k) } else { terminal.hold(k) }
            showFarDraft(k)
            return
        }
        // #2058: a local Start shows its own terminal at once; its client waits for dch's answer.
        if visible, let k = launchKey {
            interaction.follow(nil)
            if launchAnswered == k { terminal.attach(k, leave: .detach) } else { terminal.attachLaunching(k) }
            return
        }
        guard visible, let f = focusedRuntime, f.ended == nil, case .live(let s)? = f.content else {
            interaction.follow(nil)   // 4.4 (d): nothing on an ended pane takes input; hidden or not live: nothing
            // #1477: gate on, an Ended pane's terminal keeps its last frame (its client already gone)
            // (its pending focus dropped: the session it was asked for is gone)
            if AgentPaneLayout.splitsEnabled && focusedRuntime?.ended != nil { terminal.dropPendingFocus() } else {
                // #1790: hidden (closed into the grace, occluded): the shown client is kept with the rest, zero CPU; a
                // row not live: only the shown one goes
                terminal.attach(nil, leave: visible ? .detach : .keep)
            }
            // #1471 b: the session ended: its unsent-first notice goes with it (the record too: nothing can send it now).
            // An Ended pane holds `.notRunning` content; its session is the kept target's (settle(_:target:)).
            if let u = unsentFirst, let e = focusedRuntime?.ended, Self.rowID(e.target) == Self.liveRow(u.key) {
                dismissUnsentFirst()
            }
            return
        }
        let transcript = f.transcript
        interaction.ask = transcript.pendingAsk   // this session's, never the last one's
        interaction.plan = withConfigDir(transcript.pendingPlan)
        showUnsentFirst(s.key, selectedOnly: false)
        // #822: no input box (the terminal is the input); #1471: Terminal is the only mode.
        interaction.follow(nil)
        // #847: the New session form covers the pane, so no terminal under it.
        terminal.attach(newSession == nil ? s.key : nil, leave: .detach)   // #1790: the form leaves the kept ones
    }

    /// #1477 (11.2, spec 15 C): gate on, each unfocused pane's own terminal. A shown, live local session in Terminal mode
    /// attaches after the 250 ms rest (a rest under way for the same session is not restarted; at its end the pane is
    /// checked again); an Ended pane's terminal is left as it is (its last frame, no client); anything else (hidden
    /// window, not shown, Transcript, not live) detaches now. The focused pane's terminal is follow()'s, attached at once.
    /// #1477 part b: the most recently focused panes first, each session to one pane only (the focused pane's session is
    /// taken first: two clients of one session would WINCH it each to its own size and land an OSC 52 write twice), and
    /// at most attachCap - 1 beside the focused pane's (11.3). A pane refused for either is in connectPanes. A pane that
    /// is merely not shown (zoomed away, too small) in a visible window is parked: detached, its last frame kept (11.2).
    private func followUnfocusedTerminals(_ shown: Set<UUID>) {
        if focusedAt[layout.focused] != focusTick {
            focusTick += 1
            focusedAt[layout.focused] = focusTick
        }
        var taken = Set(focusedLive.map { [$0.key] } ?? [])
        var room = Self.attachCap - 1, refused: Set<UUID> = []
        if webOwner(layout.focused) != nil { room += 1 }   // #2848: a focused browser pane has no client, so none loses its place
        let index = Dictionary(uniqueKeysWithValues: layout.order.enumerated().map { ($1, $0) })
        let ranked = runtimes.values.sorted {
            (focusedAt[$0.pane] ?? 0, -(index[$0.pane] ?? 0)) > (focusedAt[$1.pane] ?? 0, -(index[$1.pane] ?? 0))
        }
        for r in ranked where r.pane != layout.focused && r.ended == nil {
            let want = unfocusedTerminalKey(r, shown)
            if let k = want, taken.contains(k) || room == 0 { refused.insert(r.pane) }
            // #902 (11.2 remote column): a shown, listed remote pane nobody picked since it was last shown: Connect, 0 spawns
            if want == nil, shown.contains(r.pane), paneRemote(r.pane) != nil { refused.insert(r.pane) }
            guard let k = want, !refused.contains(r.pane) else {
                restPending[r.pane] = nil
                if r.terminal?.key != nil {
                    if visible, unfocusedTerminalKey(r, Set(layout.order)) != nil { r.terminal?.park() } else {
                        r.terminal?.attach(nil, leave: visible ? .detach : .keep)   // #1790: as the focused pane's
                    }
                }
                continue
            }
            taken.insert(k)
            room -= 1
            if r.terminal?.key == k || restPending[r.pane] == k { continue }
            // another session: the old client is kept (#1790: the window-wide cap) and the rest waits
            if r.terminal?.key != nil { r.terminal?.attach(nil, leave: .keep) }
            restPending[r.pane] = k
            let id = r.pane
            paneAfter(Self.attachRest) { [weak self] in
                guard let self, self.restPending[id] == k else { return }
                self.restPending[id] = nil
                guard !self.closed, id != self.layout.focused, let r = self.runtimes[id], r.ended == nil,
                      self.unfocusedTerminalKey(r, self.visible ? self.shownPanes : []) == k else { return }
                self.paneTerminal(r).attach(k)
            }
        }
        if connectPanes != refused { connectPanes = refused }
    }

    private func unfocusedTerminalKey(_ r: AgentPaneRuntime, _ shown: Set<UUID>) -> AgentSessionKey? {
        guard shown.contains(r.pane) else { return nil }
        // #902 (11.2): a remote pane keeps its client unfocused only while the human's pick (its arm) holds, and the arm
        // goes with any detach (zoomed away, hidden, over the cap), so it never reattaches by itself; it counts in the cap.
        if let x = paneRemote(r.pane) {
            let k = AgentTerminalSpawn.remoteKey(host: x.host, name: x.name)
            return r.terminal?.armed == k ? k : nil
        }
        guard case .live(let s)? = r.content else { return nil }
        return s.key
    }

    /// #902: pane `pane`'s remote session while the remote list has it; nil for any other target (a remote target the
    /// list lacks stays "isn't running", 4.1).
    func paneRemote(_ pane: UUID) -> AgentSidebar.Remote? {
        guard case let .remote(h, n)? = layout.panes.first(where: { $0.id == pane })?.target else { return nil }
        return row(.remote(host: h, name: n))?.remote
    }

    /// #902 (11.2, 11.3): Connect on an unfocused pane is the human's pick: a remote pane's attach is armed, then the pane
    /// takes the focus (and so attaches, the least recently focused other pane going over the cap).
    func connectPane(_ pane: UUID) {
        if let x = paneRemote(pane), let r = runtimes[pane] {
            paneTerminal(r).arm(AgentTerminalSpawn.remoteKey(host: x.host, name: x.name))
        }
        focusPane(pane)
    }

    /// 11.2: the start order, the focused pane first, then the others in tree order.
    nonisolated static func focusedFirst(_ l: PaneLayout) -> [UUID] { [l.focused] + l.order.filter { $0 != l.focused } }

    nonisolated static func isLive(_ c: PaneContent?) -> Bool {
        if case .live? = c { return true }
        return false
    }
}


/// #1923 (operator 2026-11-24): the Full sidebar's width (Slide's overlay too), dragged at its 1 pt line. Remembered per Mac
/// (Preferences.agentSidebarWidth) in points at UI scale 1.0 and drawn times the scale: never under TIP's width
/// (AgentWindowModel.fullSidebarWidth), never over `share` of the window's content (the minimum wins), and in a window
/// below its minimum never so wide that the panes lose their last `strip`. Observed by the sidebar column alone, so a
/// drag redraws that column and the layout, not the model's other views.
@MainActor
final class AgentSidebarWidth: ObservableObject {
    static let share: CGFloat = 0.4
    /// The panes' least visible width (·s units): #1925 the window's minimum keeps it beside the sidebar column
    /// (AgentsWindow.contentMinSize), and a window still under that (an old frame) never loses it to the sidebar.
    static let strip: CGFloat = 40
    @Published private(set) var points: CGFloat? = EngineSettings.current.agentSidebarWidth.map { CGFloat($0) }
    /// The root view's content width (AgentWindowRootView writes it on a change; 0: not measured, the minimum is drawn).
    /// Publishes only when the drawn width moves, so a window resize while under the 40% line redraws nothing here.
    var content: CGFloat = 0 {
        didSet { if Self.width(stored: points, content: content) != Self.width(stored: points, content: oldValue) { objectWillChange.send() } }
    }
    /// The drawn width when the drag began; nil between drags.
    private var start: CGFloat?
    var dragging: Bool { start != nil }
    var drawn: CGFloat { Self.width(stored: points, content: content) }

    /// The drawn width for `stored` points (nil: the minimum) in a content `content` wide, at the current UI scale.
    static func width(stored: CGFloat?, content: CGFloat) -> CGFloat {
        let least = AgentWindowModel.fullSidebarWidth
        guard content > 0 else { return least }
        let w = max(least, min((stored ?? 0) * ThemeRuntime.scale, content * share))
        return max(0, min(w, content - 1 - sz(strip)))
    }

    /// The line moved `dx` points since the drag began (right is positive: wider). Kept clamped; published only on a change.
    func dragged(by dx: CGFloat) {
        let from = start ?? drawn
        start = from
        let p = Self.width(stored: (from + dx) / ThemeRuntime.scale, content: content) / ThemeRuntime.scale
        if p != points { points = p }
    }

    /// The drag is over: the width is written once (while dragging only the in-memory value moves).
    func ended() {
        start = nil
        if let points { Preferences.agentSidebarWidth = Double(points) }
    }
}
