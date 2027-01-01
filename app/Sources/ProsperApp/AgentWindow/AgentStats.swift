import AppKit
import ProsperDCH
import ProsperEngineKernel
import Foundation

// #2303: the Agent Sessions window's Stats view, phase 1: what the sessions cost and what they produce. One data source:
// the kit's `spend-report.py stats --group NAME=a,b ... --since <window> --json` (schema 1), run off main through the
// kit's own shim (the kit runner sets KIT_STATE_DIR); nothing here computes a number the document does not carry.
// The view costs nothing while closed: AgentWindowModel.stats is nil then, and no call runs.

/// The document `spend-report.py stats --json` prints (kit lib/spend/stats.py, schema 1). Every key stats.py writes as a
/// float can be null (its `rounded` turns a non-finite float into None).
struct AgentStatsDoc: Decodable, Equatable, Sendable {
    struct Window: Decodable, Equatable, Sendable { let since: String; let until: String }
    struct DayPoints: Decodable, Equatable, Sendable { let day: String; let points: Double? }
    struct HourPoints: Decodable, Equatable, Sendable { let hour: String; let points: Double? }
    struct Points: Decodable, Equatable, Sendable {
        let total: Double?
        let byDay: [DayPoints]
        let byHour: [HourPoints]
        let byAccount: [String: Double?]
        enum CodingKeys: String, CodingKey { case total, byDay = "by_day", byHour = "by_hour", byAccount = "by_account" }
    }
    struct Spend: Decodable, Equatable, Sendable {
        let main: Double?
        let workers: Double?
        var total: Double? { main.flatMap { m in workers.map { m + $0 } } }
    }
    /// All three null: no session of this part has a ledger project.
    struct Output: Decodable, Equatable, Sendable {
        let entriesClosed: Int?
        let prsMerged: Int?
        let pointsPerClosedEntry: Double?
        enum CodingKeys: String, CodingKey {
            case entriesClosed = "entries_closed", prsMerged = "prs_merged", pointsPerClosedEntry = "points_per_closed_entry"
        }
    }
    struct Reviews: Decodable, Equatable, Sendable { let pass: Int; let fail: Int }
    struct Tier: Decodable, Equatable, Sendable { let tier: String; let count: Int; let usd: Double?; let reviews: Reviews }
    struct Compactions: Decodable, Equatable, Sendable {
        let count: Int
        let medianS: Double?
        let p90S: Double?
        /// #2325: the dollars of the call after each compaction; nil: an older kit.
        var usd: Double? = nil
        enum CodingKeys: String, CodingKey { case count, medianS = "median_s", p90S = "p90_s", usd }
    }
    struct Waste: Decodable, Equatable, Sendable {
        let compactions: Compactions
        let cacheExpiryRewritesUsd: Double?
        let workersOver200k: Int
        let ackMessages: Int
        /// #2325: the dollars of worker calls at 200k context or more, and of the calls answering ack-only messages;
        /// nil: an older kit.
        var workersOver200kUsd: Double? = nil
        var ackMessagesUsd: Double? = nil
        enum CodingKeys: String, CodingKey {
            case compactions, cacheExpiryRewritesUsd = "cache_expiry_rewrites_usd", workersOver200k = "workers_over_200k"
            case ackMessages = "ack_messages", workersOver200kUsd = "workers_over_200k_usd", ackMessagesUsd = "ack_messages_usd"
        }
    }
    /// stats.py's total(): the shape of the totals, each group's totals and each session.
    struct Totals: Decodable, Equatable, Sendable {
        let points: Points
        let spendUsd: Spend
        let output: Output
        let workers: [Tier]
        let waste: Waste
        enum CodingKeys: String, CodingKey { case points, spendUsd = "spend_usd", output, workers, waste }
    }
    /// #2323: a group's defect events in the window, by its members' ledger projects (stats.py's defect_count).
    struct Defects: Decodable, Equatable, Sendable {
        let count: Int
        let failReviews: Int
        let qaFindings: Int
        enum CodingKeys: String, CodingKey { case count, failReviews = "fail_reviews", qaFindings = "qa_findings" }
    }
    /// #2323: stats.py's qa_return() keys beside `totals` are optional: an older kit has none, and each is nil then.
    struct Group: Decodable, Equatable, Sendable {
        let name: String?
        let members: [String]
        let totals: Totals
        /// The group's points inside each account's current reset week only.
        let weekPoints: Double?
        let qaSpend: Double?
        let qaShare: Double?
        let defects: Defects?
        /// null when the group has no QA spend.
        let defectsPer100UsdQa: Double?
        enum CodingKeys: String, CodingKey {
            case name, members, totals, weekPoints = "week_points", qaSpend = "qa_spend", qaShare = "qa_share", defects
            case defectsPer100UsdQa = "defects_per_100_usd_qa"
        }
    }
    /// A session: its name, whether a transcript of that name was found, its ledger project and total()'s keys inline.
    struct Session: Decodable, Equatable, Sendable {
        let name: String
        let found: Bool
        let ledgerProject: String?
        let totals: Totals
        enum CodingKeys: String, CodingKey { case name, found, ledgerProject = "ledger_project" }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            found = try c.decode(Bool.self, forKey: .found)
            ledgerProject = try c.decodeIfPresent(String.self, forKey: .ledgerProject)
            totals = try Totals(from: d)
        }
    }
    struct Unattributed: Decodable, Equatable, Sendable { let points: Double? }
    struct Reset: Decodable, Equatable, Sendable { let label: String; let at: String? }
    /// #2325: an account's linear projection of its current-week points to its reset; both null without a reset ahead.
    struct Projection: Decodable, Equatable, Sendable {
        let label: String
        let projectedPointsAtReset: Double?
        let exhaustsAt: String?
        enum CodingKeys: String, CodingKey { case label, projectedPointsAtReset = "projected_points_at_reset", exhaustsAt = "exhausts_at" }
    }
    struct Capacity: Decodable, Equatable, Sendable {
        let accountWeeks: Int
        let weekPointsUsed: Double?
        let resets: [Reset]
        /// #2325: nil: an older kit.
        var projection: [Projection]? = nil
        /// #2423: the kit's exact seat-weighted capacity (sum of seat weights x 100); nil: an older kit (before 0.4.21).
        var capacityPoints: Double? = nil
        /// The one capacity in points: the kit's exact value when it reports it, else the rounded account_weeks x 100.
        var points: Double { capacityPoints ?? Double(accountWeeks) * 100 }
        enum CodingKeys: String, CodingKey { case accountWeeks = "account_weeks", weekPointsUsed = "week_points_used", resets, projection, capacityPoints = "capacity_points" }
    }

    let schema: Int
    let window: Window
    let totals: Totals
    let groups: [Group]
    let sessions: [String: Session]
    let ungrouped: [String]
    /// #2348 G6: stats.py's `ungrouped_totals` (the ungrouped sessions' total()); nil: an older kit.
    let ungroupedTotals: Totals?
    let unattributed: Unattributed
    let capacity: Capacity
    enum CodingKeys: String, CodingKey {
        case schema, window, totals, groups, sessions, ungrouped, ungroupedTotals = "ungrouped_totals", unattributed, capacity
    }

    enum DecodeError: Error, Equatable { case schema(Int) }

    /// Off main (the view's loader). A schema other than 1 is refused, never read as if it were 1.
    static func decode(_ data: Data) throws -> AgentStatsDoc {
        let doc = try JSONDepth.decode(AgentStatsDoc.self, from: data)
        guard doc.schema == 1 else { throw DecodeError.schema(doc.schema) }
        return doc
    }
}

/// The picker's windows; 7 days is the default.
enum AgentStatsWindow: String, CaseIterable, Identifiable, Sendable {
    case today, week, month
    var id: String { rawValue }
    var label: String {
        switch self { case .today: "Today"; case .week: "7 days"; case .month: "30 days" }
    }
    /// stats.py's `when`: `<n>d`, or "YYYY-MM-DD HH:MM" local time (Today: the day's start).
    func since(now: Date, calendar: Calendar = .current) -> String {
        switch self {
        case .week: return "7d"
        case .month: return "30d"
        case .today:
            let c = calendar.dateComponents([.year, .month, .day], from: now)
            return String(format: "%04d-%02d-%02d 00:00", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
    }
}

/// Which group a level shows: a sidebar group by name, or the sessions in none (the document's `ungrouped`).
enum AgentStatsGroupRef: Hashable, Sendable {
    case named(String), ungrouped
    var title: String {
        switch self { case .named(let n): n; case .ungrouped: AgentStatsTable.ungroupedTitle }
    }
}

/// The three levels: Overview > Group > Session. A level carries its own path, so back and the breadcrumb need no stack.
enum AgentStatsLevel: Hashable, Sendable {
    case overview
    case group(AgentStatsGroupRef)
    /// A session, under its group (nil: opened with no group known, so back goes to the overview).
    case session(AgentStatsGroupRef?, String)

    static let overviewTitle = "All sessions"

    /// One level up; nil at the overview (back there closes Stats).
    var parent: AgentStatsLevel? {
        switch self {
        case .overview: nil
        case .group: .overview
        case .session(let g, _): g.map { .group($0) } ?? .overview
        }
    }

    /// "All sessions > Group > Session": each part's title and the level a click on it opens.
    var crumbs: [(title: String, level: AgentStatsLevel)] { crumbs(named: { $0 }) }

    /// #2348 G5: the crumbs with a session's shown name (AgentStatsModel.displayName).
    func crumbs(named name: (String) -> String) -> [(title: String, level: AgentStatsLevel)] {
        var out: [(String, AgentStatsLevel)] = [(Self.overviewTitle, .overview)]
        switch self {
        case .overview: break
        case .group(let g): out.append((g.title, self))
        case .session(let g, let n):
            if let g { out.append((g.title, .group(g))) }
            out.append((name(n), self))
        }
        return out
    }
}

/// What a Stats key does (AgentsNSWindow takes it while Stats is open).
enum AgentStatsKey: Equatable {
    case back, up, down, drill

    /// Escape and Command-[ go back; the arrows move the selection; Return (keypad Enter too) drills down.
    static func of(keyCode: UInt16, flags: NSEvent.ModifierFlags, chars: String?) -> AgentStatsKey? {
        let mods = flags.intersection([.command, .option, .control, .shift])
        if mods == .command, chars == "[" { return .back }
        guard mods.isEmpty else { return nil }
        switch keyCode {
        case 53: return .back
        case 126: return .up
        case 125: return .down
        case 36, 76: return .drill
        default: return nil
        }
    }
}

/// The kit call: the tool's path, each sidebar group's current members, the window.
enum AgentStatsRequest {
    static let tool = "spend-report.py"

    /// The name stats.py keys a session by (its Claude transcript's custom title, else agent name, else file id): dch's
    /// harness title, else the Claude session id. nil: not a Claude session (nothing to pass).
    static func claudeName(_ s: AgentSession) -> String? {
        let h = s.harness.trimmingCharacters(in: .whitespacesAndNewlines)
        if !h.isEmpty { return h }
        if let id = s.claudeSessionID, !id.isEmpty { return id }
        return nil
    }

    /// #2348 G5: each app session's Claude session id to its shown title, for a document session stats.py could only
    /// key by its file id (a transcript with no custom title).
    static func titles(sessions: [AgentSession]) -> [String: String] {
        var out: [String: String] = [:]
        for s in sessions {
            guard let id = s.claudeSessionID, !id.isEmpty else { continue }
            let t = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, t != id { out[id] = t }
        }
        return out
    }

    /// The sidebar's groups as it draws them (AgentIsland.split: pattern matches plus manual moves), each with its
    /// members' Claude names, in the sidebar's order.
    static func groups(sessions: [AgentSession], groups: [SessionGroup]) -> [(name: String, members: [String])] {
        AgentIsland.split(sessions, groups: groups).groups.map { g in
            (g.group.name, g.sessions.compactMap(claudeName))
        }
    }

    /// A group name as stats.py keys it: `name.strip()` (Python's whitespace: Unicode White_Space plus the 0x1C-0x1F
    /// separators, which Swift's whitespacesAndNewlines lacks). The argv and every lookup use this one rule.
    static func kitName(_ name: String) -> String { name.trimmingCharacters(in: pyWhitespace) }
    private static let pyWhitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{1C}\u{1D}\u{1E}\u{1F}"))

    /// The argv: `<bin>/spend-report.py stats --group=NAME=a,b ... --since <w> --json`. `--group=` keeps a name that
    /// starts with "-" a value. shortcut: a group name holding "=" or a member holding "," cannot be said in stats.py's
    /// NAME=a,b form; that group or member is left out (its numbers go to Ungrouped). Upgrade: a JSON groups file.
    static func argv(tool: String, groups: [(name: String, members: [String])], window: AgentStatsWindow,
                     now: Date, calendar: Calendar = .current) -> [String] {
        var out = [tool, "stats"]
        for g in groups where !g.name.contains("=") && !kitName(g.name).isEmpty {
            out.append("--group=" + g.name + "=" + g.members.filter { !$0.contains(",") }.joined(separator: ","))
        }
        return out + ["--since", window.since(now: now, calendar: calendar), "--json"]
    }

    /// The first live kit bin holding an executable spend-report.py (the kit's shim, which runs it under the kit runner).
    static func toolPath(bins: [String], executable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        bins.lazy.map { $0 + "/" + tool }.first(where: executable)
    }
}

/// Runs the kit call; a fake in tests.
protocol AgentStatsRunning: Sendable {
    func run(_ argv: [String]) async throws -> Data
}

struct AgentStatsFailure: Error, Equatable { let reason: String }

/// The live runner: the argv run as a child (never on main), stdout returned, a non-zero exit thrown with stderr's last
/// line. A cancelled load terminates the child.
struct AgentStatsProcessRunner: AgentStatsRunning {
    /// The child and its pipes, handed between the reading task and the cancel handler (Process is not Sendable; the
    /// handler only terminates). The lock orders start against cancel: a cancel before start stops the launch, one
    /// after it terminates the child (harmless once it has exited). The detached task does not inherit cancellation,
    /// so `cancelled` is the source of truth.
    private final class Child: @unchecked Sendable {
        let p = Process(), out = Pipe(), err = Pipe()
        private let lock = NSLock()
        private var cancelled = false, started = false

        func start() throws {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                try p.run()
                started = true
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                if started, p.isRunning { p.terminate() }
            }
        }
    }

    func run(_ argv: [String]) async throws -> Data {
        guard let exe = argv.first else { throw AgentStatsFailure(reason: "no command") }
        let c = Child()
        c.p.executableURL = URL(fileURLWithPath: exe)
        c.p.arguments = Array(argv.dropFirst())
        c.p.standardOutput = c.out
        c.p.standardError = c.err
        c.p.standardInput = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try c.start()
                let errData = Task.detached { c.err.fileHandleForReading.readDataToEndOfFile() }
                let data = c.out.fileHandleForReading.readDataToEndOfFile()
                c.p.waitUntilExit()
                let e = await errData.value
                guard c.p.terminationStatus == 0 else {
                    let last = String(decoding: e, as: UTF8.self).split(separator: "\n").last.map(String.init)
                    throw AgentStatsFailure(reason: last ?? "spend-report.py exited \(c.p.terminationStatus)")
                }
                return data
            }.value
        } onCancel: {
            c.cancel()
        }
    }
}

/// One comparison table row: a child of the level (a group, a session, an account), its KPI numbers and where a click
/// goes. A nil number is one the document does not carry.
struct AgentStatsRow: Identifiable, Equatable {
    let id: String
    let name: String
    var points: Double?
    var spend: Double?
    var closed: Int?
    var prs: Int?
    var perClosed: Double?
    /// #2304: the row's points as a share of a week's capacity (the kit's capacity points, else account_weeks x 100); nil: no points or no capacity.
    var capacityShare: Double?
    /// #2305: the waste columns: compactions and the cache rewrites after idle gaps (USD), as read.
    var compactions: Int?
    /// #2325: the compactions' dollars as a share of the row's spend; nil: no USD key (an older kit) or no spend.
    var compactionsShare: Double?
    var rewrites: Double?
    /// #2323: a group's defects per $100 of QA spend; nil: no QA spend, an older kit, or not a group.
    var qaReturn: Double?
    /// Ungrouped and Unattributed: dimmed, always last.
    var dimmed = false
    var note: String?
    var target: AgentStatsLevel?
}

enum AgentStatsColumn: String, CaseIterable, Hashable {
    case name, points, spend, closed, prs, perClosed, capacityShare, qaReturn, compactions, rewrites
    var title: String {
        switch self {
        case .name: "Name"; case .points: "Points"; case .spend: "Spend"
        case .closed: "Closed"; case .prs: "PRs merged"; case .perClosed: "Pts / entry"; case .capacityShare: "Of capacity"
        case .qaReturn: "QA return"
        case .compactions: "Compactions"; case .rewrites: "Idle rewrites"
        }
    }

    /// A row's number in this column (nil: the document does not carry it; Name: none). Sort and #2349 R5's column
    /// visibility both read it.
    func value(_ r: AgentStatsRow) -> Double? {
        switch self {
        case .name: nil
        case .points: r.points
        case .spend: r.spend
        case .closed: r.closed.map(Double.init)
        case .prs: r.prs.map(Double.init)
        case .perClosed: r.perClosed
        case .capacityShare: r.capacityShare
        case .qaReturn: r.qaReturn
        case .compactions: r.compactions.map(Double.init)
        case .rewrites: r.rewrites
        }
    }

    /// #2349 R5: the columns stats.py fills only through a session's ledger project.
    static let ledgerColumns: [AgentStatsColumn] = [.closed, .prs, .perClosed]
}

struct AgentStatsSort: Equatable {
    var column: AgentStatsColumn = .points
    var descending = true

    /// A header click: the same column flips, another one starts highest first (Name: A to Z).
    mutating func click(_ c: AgentStatsColumn) {
        if c == column { descending.toggle() } else { column = c; descending = c != .name }
    }

    /// The rows in this order; a missing number sorts last either way; dimmed rows stay at the bottom in their order;
    /// ties by name.
    func apply(_ rows: [AgentStatsRow]) -> [AgentStatsRow] {
        func key(_ r: AgentStatsRow) -> Double? { column.value(r) }
        let sorted = rows.filter { !$0.dimmed }.sorted { a, b in
            if column == .name {
                let o = a.name.localizedStandardCompare(b.name)
                return o == .orderedSame ? a.id < b.id : (o == .orderedAscending) != descending
            }
            switch (key(a), key(b)) {
            case let (x?, y?) where x != y: return descending ? x > y : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        return sorted + rows.filter(\.dimmed)
    }
}

/// The level's numbers from the document; reads only, sums nothing.
enum AgentStatsTable {
    static let ungroupedTitle = "Ungrouped"
    static let unattributedTitle = "Unattributed"

    /// #2323: a group's share of capacity is its week_points (its current reset week only) when stats.py carries them,
    /// else (an older kit, a session) the window's points as before.
    static func row(_ id: String, _ name: String, _ t: AgentStatsDoc.Totals, capacity: AgentStatsDoc.Capacity,
                    group: AgentStatsDoc.Group? = nil, target: AgentStatsLevel?) -> AgentStatsRow {
        AgentStatsRow(id: id, name: name, points: t.points.total, spend: t.spendUsd.total, closed: t.output.entriesClosed,
                      prs: t.output.prsMerged, perClosed: t.output.pointsPerClosedEntry,
                      capacityShare: share(group?.weekPoints ?? t.points.total, capacity), compactions: t.waste.compactions.count,
                      compactionsShare: spendShare(t.waste.compactions.usd, t), rewrites: t.waste.cacheExpiryRewritesUsd, qaReturn: group?.defectsPer100UsdQa, target: target)
    }

    /// #2325: a waste USD figure as a share of the same totals' spend; nil without the figure or a spend above zero.
    static func spendShare(_ usd: Double?, _ t: AgentStatsDoc.Totals) -> Double? {
        guard let usd, let s = t.spendUsd.total, s > 0 else { return nil }
        return usd / s
    }

    /// #2304: points as a share of a week's capacity (each counted account-week is 100 points); nil without either.
    static func share(_ points: Double?, _ c: AgentStatsDoc.Capacity) -> Double? {
        guard let points, c.points > 0 else { return nil }
        return points / c.points
    }

    /// INFO-2: a sidebar group's entry in the document, found by stats.py's stripped name.
    static func group(_ d: AgentStatsDoc, _ name: String) -> AgentStatsDoc.Group? {
        let k = AgentStatsRequest.kitName(name)
        return d.groups.first { $0.name == k }
    }

    /// The level's totals (its KPI strip); nil: the document has none for it (Ungrouped, an unknown group or session).
    static func totals(_ d: AgentStatsDoc, _ l: AgentStatsLevel) -> AgentStatsDoc.Totals? {
        switch l {
        case .overview: d.totals
        case .group(.named(let n)): group(d, n)?.totals
        case .group(.ungrouped): d.ungroupedTotals
        case .session(_, let n): d.sessions[n]?.totals
        }
    }

    /// The children compared at a level: the groups (then Ungrouped and Unattributed, dimmed) at the overview, the
    /// members inside a group; a session has none (its account mix is its own table).
    /// #2348 G5: `name` turns a session's document name into the shown one (AgentStatsModel.displayName).
    static func children(_ d: AgentStatsDoc, _ l: AgentStatsLevel, name: (String) -> String = { $0 }) -> [AgentStatsRow] {
        func sessions(_ names: [String], _ g: AgentStatsGroupRef) -> [AgentStatsRow] {
            names.map { n in
                d.sessions[n].map { row("s:" + n, name(n), $0.totals, capacity: d.capacity, target: .session(g, n)) }
                    ?? AgentStatsRow(id: "s:" + n, name: name(n), note: "no activity", target: .session(g, n))
            }
        }
        switch l {
        case .overview:
            var out = d.groups.enumerated().map { i, g in
                row("g:\(i)", g.name ?? "Sessions", g.totals, capacity: d.capacity, group: g, target: g.name.map { .group(.named($0)) })
            }
            // #2325 n2: beside groups measured on this week's points, Unattributed's window points are no comparable share
            let weekBased = d.groups.contains { $0.weekPoints != nil }
            if !d.ungrouped.isEmpty {
                // #2348 G6: the row carries ungrouped_totals when the kit writes them (an older kit: the count only);
                // like Unattributed, its window points are no share beside week-based groups
                var u = d.ungroupedTotals.map { row("ungrouped", ungroupedTitle, $0, capacity: d.capacity, target: .group(.ungrouped)) }
                    ?? AgentStatsRow(id: "ungrouped", name: ungroupedTitle, target: .group(.ungrouped))
                if weekBased { u.capacityShare = nil }
                u.dimmed = true
                u.note = d.ungrouped.count == 1 ? "1 session" : "\(d.ungrouped.count) sessions"
                out.append(u)
            }
            out.append(AgentStatsRow(id: "unattributed", name: unattributedTitle, points: d.unattributed.points,
                                     capacityShare: weekBased ? nil : share(d.unattributed.points, d.capacity), dimmed: true))
            return out
        case .group(.named(let n)): return sessions(group(d, n)?.members ?? [], .named(n))
        case .group(.ungrouped): return sessions(d.ungrouped, .ungrouped)
        case .session: return []
        }
    }

    /// A session's account mix: each account label's points, highest first.
    static func accounts(_ t: AgentStatsDoc.Totals) -> [AgentStatsRow] {
        t.points.byAccount.map { AgentStatsRow(id: "a:" + $0.key, name: $0.key, points: $0.value) }
            .sorted { ($0.points ?? -1, $1.name) > ($1.points ?? -1, $0.name) }
    }

    /// #2304: the levels that show the capacity block (week used, resets, each row's share): the group comparison
    /// (overview) and a group; the levels that show the per-tier worker charts: the overview and a session.
    static func showsCapacity(_ l: AgentStatsLevel) -> Bool {
        if case .session = l { return false }
        return true
    }
    static func showsTiers(_ l: AgentStatsLevel) -> Bool {
        if case .group = l { return false }
        return true
    }

    /// h1: the sections under the chart, top to bottom, each from the level's own totals and each at most once: the
    /// comparison table (or a session's account mix), the capacity block, workers by tier, waste.
    enum Section: Equatable, Identifiable {
        case table, accounts(AgentStatsDoc.Totals), noSession, resets, workers(AgentStatsDoc.Totals), waste([WasteLine])
        var id: String {
            switch self {
            case .table: "table"; case .accounts: "accounts"; case .noSession: "none"; case .resets: "resets"
            case .workers: "workers"; case .waste: "waste"
            }
        }
    }

    static func sections(_ d: AgentStatsDoc, _ l: AgentStatsLevel) -> [Section] {
        var out: [Section] = []
        if case .session(_, let n) = l {
            guard let s = d.sessions[n] else { return [.noSession] }
            out.append(.accounts(s.totals))
        } else {
            out.append(.table)
        }
        if showsCapacity(l) { out.append(.resets) }
        if showsTiers(l), let t = totals(d, l) { out.append(.workers(t)) }
        let w = waste(d, l)
        if !w.isEmpty { out.append(.waste(w)) }
        return out
    }

    /// #2349 R1: each section's header, by level: the comparison names what it compares.
    static func sectionTitle(_ s: Section, _ l: AgentStatsLevel) -> String {
        switch s {
        case .table: l == .overview ? "Groups" : "Sessions"
        case .accounts: "Account mix"
        case .noSession: "Session"
        case .resets: "Weekly resets"
        case .workers: "Workers by tier"
        case .waste: "Waste"
        }
    }

    /// #2349 R1: the page's blocks top to bottom: the summary tiles, the burn chart, then sections(d, l) in its order.
    static let summaryTitle = "Summary"
    static let burnTitle = "Burn"

    /// One bar of a tier chart: the tier (x), its series (the colour) and the value as the document carries it.
    struct TierBar: Equatable { let tier: String; let series: String; let value: Double }

    /// #2348 G7: one key per tier. stats.py takes a claim's `--worker` text, a description's `[model/x]` or the agent
    /// type as written, so one tier arrives as claude-opus-5-5/low, opus-5.5/low and opus/low. As the kit's todo.py
    /// norm_tier: a known model family (an optional "claude-" and a version of digits, "." and "-" dropped), then its
    /// effort when the effort is a known word; an effort that is not one ("opus/10") leaves the model alone. Anything
    /// else (an agent type: haiku is a family, claude-code-guide and web-fetch are not; "?", "main") is kept as written.
    static func tierKey(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        var model = Substring(parts.first ?? "")
        if model.hasPrefix("claude-") { model = model.dropFirst(7) }
        guard let family = tierFamilies.first(where: { f in
            model.hasPrefix(f) && model.dropFirst(f.count).allSatisfy { "0123456789.-".contains($0) }
        }) else { return raw }
        let effort = parts.count > 1 ? String(parts[1]) : ""
        return tierEfforts.contains(effort) ? family + "/" + effort : family
    }
    static let tierFamilies = ["opus", "sonnet", "haiku", "fable"]
    static let tierEfforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    /// #2348 G7: the totals' tiers merged by tierKey, in key order (stats.py's order): runs and verdicts add up (an
    /// overflow stops at Int.max); spend adds up, null when any merged part's is null (never read as zero).
    static func workers(_ t: AgentStatsDoc.Totals) -> [AgentStatsDoc.Tier] {
        func add(_ a: Int, _ b: Int) -> Int { let (r, o) = a.addingReportingOverflow(b); return o ? Int.max : r }
        var out: [String: AgentStatsDoc.Tier] = [:]
        for w in t.workers {
            let k = tierKey(w.tier)
            guard let o = out[k] else { out[k] = .init(tier: k, count: w.count, usd: w.usd, reviews: w.reviews); continue }
            out[k] = .init(tier: k, count: add(o.count, w.count), usd: o.usd.flatMap { a in w.usd.map { a + $0 } },
                           reviews: .init(pass: add(o.reviews.pass, w.reviews.pass), fail: add(o.reviews.fail, w.reviews.fail)))
        }
        return out.values.sorted { $0.tier < $1.tier }
    }

    /// Spend by tier (stats.py's `tier`, model/effort): a tier with no list-price spend (only reviews) is left out.
    static func tierSpend(_ t: AgentStatsDoc.Totals) -> [TierBar] {
        workers(t).compactMap { w in w.usd.flatMap { $0 > 0 ? TierBar(tier: w.tier, series: "Spend", value: $0) : nil } }
    }

    /// Reviews by the reviewed tier: Pass and Fail stacked, zero counts left out.
    static func tierReviews(_ t: AgentStatsDoc.Totals) -> [TierBar] {
        workers(t).flatMap { w in
            [("Pass", w.reviews.pass), ("Fail", w.reviews.fail)].compactMap { s, n in
                n > 0 ? TierBar(tier: w.tier, series: s, value: Double(n)) : nil
            }
        }
    }

    /// Each account's next weekly reset as read (label, when); "no reading" when stats.py has none for it. #2325: then
    /// its projection, when shown (projectionText).
    static func resets(_ d: AgentStatsDoc, timeZone: TimeZone = .current) -> [(label: String, at: String)] {
        d.capacity.resets.map { r in
            let at = r.at.flatMap { resetText($0, timeZone: timeZone) } ?? "no reading"
            return (r.label, at + (projectionText(d, r, timeZone: timeZone).map { " \u{00B7} " + $0 } ?? ""))
        }
    }

    /// #2325: the minimum time into the reset week before a projection shows: one day.
    static let projectionMinElapsed: TimeInterval = 86400

    /// #2325: an account's projection, worded as one: "projected 140 at reset" plus ", runs out ~<time>" when the line
    /// crosses 100 first. stats.py's line is the last reading's points over the time since the week began, so it is noise
    /// early in the week: hidden while the window's end (`window.until`, the time stats.py projects from) is under a day
    /// past the week's start (the reset minus 7 days). Hidden too without a reset time, a projection or its points.
    static func projectionText(_ d: AgentStatsDoc, _ r: AgentStatsDoc.Reset, timeZone: TimeZone = .current) -> String? {
        let iso = ISO8601DateFormatter()
        guard let p = d.capacity.projection?.first(where: { $0.label == r.label }), let pts = p.projectedPointsAtReset,
              let reset = r.at.flatMap(iso.date(from:)), let until = iso.date(from: d.window.until),
              until.timeIntervalSince(reset.addingTimeInterval(-7 * 86400)) >= projectionMinElapsed else { return nil }
        let out = p.exhaustsAt.flatMap { resetText($0, timeZone: timeZone) }.map { ", runs out ~" + $0 } ?? ""
        return "projected " + points(pts) + " at reset" + out
    }

    /// stats.py's ISO time (`iso`) shown as "Sat 5 Dec, 10:00" in the given zone; nil: not a time it writes.
    static func resetText(_ iso: String, timeZone: TimeZone = .current) -> String? {
        guard let t = ISO8601DateFormatter().date(from: iso) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "EEE d MMM, HH:mm"
        return f.string(from: t)
    }

    /// #2355: `part` is the shown label only; `id` (the row id: "s:" + document name, "g:" + group index) is the series.
    typealias BurnBar = (x: String, part: String, points: Double, id: String)

    /// The chart's bars: (time, part, points) over the window, by hour for Today, else by day, one part per child
    /// (the level's own name at a session, or at a level with no children). #2348 G2: in time order (a category axis
    /// takes its order from the first bar of each value, and each part's series starts on its own first day), sorted
    /// on the full day or hour so a window across a year end stays in order; one time keeps its parts' order. G5:
    /// `name` turns a session's document name into the shown one.
    static func burn(_ d: AgentStatsDoc, _ l: AgentStatsLevel, hourly: Bool, name: (String) -> String = { $0 }) -> [BurnBar] {
        func series(_ t: AgentStatsDoc.Totals, _ part: String, _ id: String) -> [(key: String, bar: BurnBar)] {
            hourly ? t.points.byHour.compactMap { h in h.points.map { (h.hour, (String(h.hour.suffix(5)), part, $0, id)) } }
                : t.points.byDay.compactMap { x in x.points.map { (x.day, (String(x.day.suffix(5)), part, $0, id)) } }
        }
        func members(_ ms: [String]) -> [(key: String, bar: BurnBar)] {
            ms.flatMap { m in d.sessions[m].map { series($0.totals, name(m), "s:" + m) } ?? [] }
        }
        let out: [(key: String, bar: BurnBar)] = switch l {
        case .overview: d.groups.enumerated().flatMap { i, g in series(g.totals, g.name ?? "Sessions", "g:\(i)") }
        case .group(.named(let n)): members(group(d, n)?.members ?? [])
        case .group(.ungrouped): members(d.ungrouped)
        case .session(_, let n): d.sessions[n].map { series($0.totals, name(n), "s:" + n) } ?? []
        }
        return out.enumerated().sorted { ($0.element.key, $0.offset) < ($1.element.key, $1.offset) }.map(\.element.bar)
    }

    /// #2348 G1: the most parts a burn chart colours one by one; the rest are summed per time as `otherPart`.
    static let burnPartCap = 8
    static let otherPart = "Other"
    /// #2355: Other's series id: no row id has this form.
    static let otherID = "other"

    /// #2348 G1: the burn chart's series and its key: at most `cap` parts, those with the most points in the window
    /// (ties by name), then the rest summed per time as "Other" (only when more than `cap` parts). The bars keep their
    /// time order; `parts` is the colour key's order (the chart draws no legend of its own, so a level with a hundred
    /// sessions keys nine colours under the chart and nothing draws over the table).
    static func burnSeries(_ bars: [BurnBar], cap: Int = burnPartCap) -> (bars: [BurnBar], parts: [String], ids: [String]) {
        // #2355: a series is its row id; the label (`part`) only names it, so equal labels stay two series
        var sums: [String: Double] = [:], label: [String: String] = [:], firstSeen: [String] = []
        for b in bars {
            if sums[b.id] == nil { firstSeen.append(b.id); label[b.id] = b.part }
            sums[b.id, default: 0] += b.points
        }
        let ranked = firstSeen.sorted { a, b in
            let (x, y) = (sums[a] ?? 0, sums[b] ?? 0)
            if x != y { return x > y }
            let (la, lb) = (label[a] ?? "", label[b] ?? "")
            return la != lb ? la.localizedStandardCompare(lb) == .orderedAscending : a < b
        }
        let names = { (ids: [String]) in ids.map { label[$0] ?? "" } }
        guard ranked.count > cap else { return (bars, names(ranked), ranked) }
        let top = Array(ranked.prefix(max(cap, 0))), kept = Set(top)
        var out: [BurnBar] = [], other: [String: Int] = [:]
        for b in bars {
            if kept.contains(b.id) { out.append(b); continue }
            if let i = other[b.x] { out[i].points += b.points } else { other[b.x] = out.count; out.append((b.x, otherPart, b.points, otherID)) }
        }
        return (out, names(top) + [otherPart], top + [otherID])
    }

    struct WasteLine: Equatable { let title: String; let value: String }

    /// #2305: the level's waste, at every level with totals (none for Ungrouped): compactions with their median and p90
    /// duration, cache rewrites after idle gaps with their share of the level's spend (only when the spend is in the
    /// document and above zero), workers past a 200k peak context and courtesy-only messages. #2325: compactions, workers
    /// and messages add their dollars and share of spend when the kit carries the USD key (an older kit: counts only). A
    /// null is shown as a dash or left out, never as zero.
    static func waste(_ d: AgentStatsDoc, _ l: AgentStatsLevel) -> [WasteLine] {
        guard let t = totals(d, l) else { return [] }
        let w = t.waste, c = w.compactions
        let durations = [c.medianS.map { "median " + seconds($0) }, c.p90S.map { "p90 " + seconds($0) }].compactMap { $0 }
        var rewrites = w.cacheExpiryRewritesUsd.map(usd) ?? "\u{2014}"
        if let r = w.cacheExpiryRewritesUsd, let s = t.spendUsd.total, s > 0 { rewrites += " \u{00B7} " + percentFine(r / s) + " of spend" }
        func dollars(_ u: Double?) -> [String] {
            guard let u else { return [] }
            return [usd(u)] + (spendShare(u, t).map { [percentFine($0) + " of spend"] } ?? [])
        }
        return [WasteLine(title: "Compactions", value: ([String(c.count)] + durations + dollars(c.usd)).joined(separator: " \u{00B7} ")),
                WasteLine(title: "Cache rewrites after idle gaps", value: rewrites),
                WasteLine(title: "Workers past 200k peak context",
                          value: ([String(w.workersOver200k)] + dollars(w.workersOver200kUsd)).joined(separator: " \u{00B7} ")),
                WasteLine(title: "Courtesy-only messages", value: ([String(w.ackMessages)] + dollars(w.ackMessagesUsd)).joined(separator: " \u{00B7} "))]
    }

    struct KPI: Equatable { let title: String; let value: String; let detail: String? }

    /// The strip: week points used of capacity (overview and group, #2304), points in the window (with its share of
    /// capacity), spend, entries closed, PRs merged, points per closed entry. A number the document lacks is left out.
    static func kpis(_ d: AgentStatsDoc, _ l: AgentStatsLevel) -> [KPI] {
        guard let t = totals(d, l) else { return [] }
        let cap = d.capacity.points
        var out: [KPI] = []
        if showsCapacity(l), cap > 0, let used = d.capacity.weekPointsUsed {
            // n2: the capacity reading is account-wide; beside a group's own points it says so
            // #2348 G10: this one counts each account's current reset week only; Points below counts the whole window
            out.append(KPI(title: l == .overview ? "Week used" : "Week used (all accounts)", value: points(used),
                           detail: "of \(points(cap)) this reset week" + (d.capacity.accountWeeks > 0 ? " (\(d.capacity.accountWeeks) account-weeks)" : "")))
        }
        let g: AgentStatsDoc.Group? = if case .group(.named(let n)) = l { group(d, n) } else { nil }
        if let p = t.points.total {
            // #2323: a group's share from its current-week points when the kit carries them; #2325 n1: named in the detail,
            // so the percent visibly comes from them and not from the window's value above it
            let detail = g?.weekPoints.map { points($0) + " this week \u{00B7} " + percent($0 / cap) + " of capacity" }
                ?? "whole window \u{00B7} " + percent(p / cap) + " of one week's capacity"
            out.append(KPI(title: "Points", value: points(p), detail: cap > 0 ? detail : nil))
        }
        if let s = t.spendUsd.total { out.append(KPI(title: "Spend", value: usd(s), detail: "list price")) }
        if let c = t.output.entriesClosed { out.append(KPI(title: "Entries closed", value: "\(c)", detail: nil)) }
        if let m = t.output.prsMerged { out.append(KPI(title: "PRs merged", value: "\(m)", detail: nil)) }
        if let e = t.output.pointsPerClosedEntry { out.append(KPI(title: "Points per entry", value: points(e), detail: "per closed entry")) }
        if let q = g?.defects { out.append(qaKPI(q, g)) }
        return out
    }

    /// #2323: a group's QA return: defects per $100 of QA spend, with the QA share of its spend; with no QA spend, the
    /// defect count alone (no rate is invented).
    static func qaKPI(_ q: AgentStatsDoc.Defects, _ g: AgentStatsDoc.Group?) -> KPI {
        let defects = q.count == 1 ? "1 defect" : "\(q.count) defects"
        guard let r = g?.defectsPer100UsdQa, let qa = g?.qaSpend else { return KPI(title: "QA return", value: defects, detail: "no QA spend") }
        let share = g?.qaShare.map { " \u{00B7} " + percent($0) + " of spend" } ?? ""
        return KPI(title: "QA return", value: points(r), detail: "defects / $100 QA (\(defects), \(usd(qa)))" + share)
    }

    /// #2348 G5: stats.py keys a session with no custom title or agent name by its transcript's file id (a UUID): its
    /// app title when one is known, else the id's first 8 characters and an ellipsis. Any other name as written.
    static func displayName(_ n: String, titles: [String: String]) -> String {
        if let t = titles[n] { return t }
        return UUID(uuidString: n) == nil ? n : String(n.prefix(8)) + "\u{2026}"
    }

    static func points(_ v: Double) -> String { String(format: v >= 100 ? "%.0f" : "%.1f", v) }
    static func usd(_ v: Double) -> String { String(format: v >= 1000 ? "$%.0f" : "$%.2f", v) }
    static func percent(_ v: Double) -> String { String(format: "%.0f%%", v * 100) }
    /// #2305: a share that is often under 1% (waste of spend): one decimal below 10%.
    static func percentFine(_ v: Double) -> String { String(format: v < 0.1 ? "%.1f%%" : "%.0f%%", v * 100) }
    static func seconds(_ v: Double) -> String { String(format: "%.0f s", v) }
}

/// The open Stats view's state: the level, the window, the one call's answer, each level's selection and scroll place.
@MainActor
final class AgentStatsModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case loaded(AgentStatsDoc)
        case failed(String)
    }

    @Published var level: AgentStatsLevel
    @Published var window: AgentStatsWindow = .week
    @Published private(set) var phase: Phase = .loading
    @Published var sort = AgentStatsSort()
    /// Each level's selected row id.
    @Published var selection: [AgentStatsLevel: String] = [:]
    /// Each level's top row id, so coming back keeps its place (not published: the scroll view writes it).
    var scroll: [AgentStatsLevel: String] = [:]

    let groups: [(name: String, members: [String])]
    let tool: String?
    let runner: AgentStatsRunning
    var now: () -> Date = Date.init
    private var task: Task<Void, Never>?
    private var generation = 0
    /// #2348 G5: a Claude session id to its shown title (AgentStatsRequest.titles), from the opener.
    nonisolated let titles: [String: String]
    /// The argv of the last call (tests read it).
    private(set) var lastArgv: [String]?

    init(level: AgentStatsLevel, groups: [(name: String, members: [String])], tool: String?, runner: AgentStatsRunning,
         titles: [String: String] = [:]) {
        self.titles = titles
        self.level = level
        self.groups = groups
        self.tool = tool
        self.runner = runner
    }

    static let noTool = "The kit's spend-report.py is not available: install or update the agent kit and switch its tools on."

    /// The one call for the current window, run and decoded off main; a newer call drops an older answer.
    func load() {
        task?.cancel()
        generation += 1
        let gen = generation
        phase = .loading
        guard let tool else { phase = .failed(Self.noTool); return }
        let argv = AgentStatsRequest.argv(tool: tool, groups: groups, window: window, now: now())
        lastArgv = argv
        let runner = runner
        task = Task { [weak self] in
            // n3: a detached task does not inherit cancellation; stop() or a newer load cancels it here, so the
            // runner's own handler terminates the child
            let work = Task.detached(priority: .userInitiated) { () -> Result<AgentStatsDoc, Error> in
                do { return .success(try AgentStatsDoc.decode(try await runner.run(argv))) } catch { return .failure(error) }
            }
            let r = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, gen == self.generation, !Task.isCancelled else { return }
            switch r {
            case .success(let d): self.phase = .loaded(d)
            case .failure(let e): self.phase = .failed(Self.reason(e))
            }
        }
    }

    func setWindow(_ w: AgentStatsWindow) {
        guard w != window else { return }
        window = w
        load()
    }

    static func reason(_ e: Error) -> String {
        switch e {
        case let f as AgentStatsFailure: "spend-report.py failed: " + f.reason
        case AgentStatsDoc.DecodeError.schema(let n): "spend-report.py answered schema \(n); this Prosper reads schema 1."
        case is DecodingError: "spend-report.py's answer could not be read."
        default: "spend-report.py could not run: " + e.localizedDescription
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// One level up; false at the overview (the caller closes Stats).
    func back() -> Bool {
        guard let p = level.parent else { return false }
        level = p
        return true
    }

    func open(_ l: AgentStatsLevel) { level = l }

    /// The comparison rows of the current level in the shown order (none until the call returns).
    var rows: [AgentStatsRow] {
        guard case .loaded(let d) = phase else { return [] }
        return sort.apply(AgentStatsTable.children(d, level, name: displayName))
    }

    /// #2348 G5: a session's document name as shown (AgentStatsTable.displayName with this model's titles).
    nonisolated func displayName(_ n: String) -> String { AgentStatsTable.displayName(n, titles: titles) }

    /// The arrows: the selection moves one drillable-or-not row, clamped; none selected: the first (down) or last (up).
    func move(_ by: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        let i = selection[level].flatMap { ids.firstIndex(of: $0) }
        let next = i.map { min(max($0 + by, 0), ids.count - 1) } ?? (by > 0 ? 0 : ids.count - 1)
        selection[level] = ids[next]
    }

    /// Return or a click: the selected row's level, when it has one.
    func drillSelected() {
        guard let id = selection[level], let t = rows.first(where: { $0.id == id })?.target else { return }
        level = t
    }

    /// A Stats key; false: back at the overview, so Stats closes.
    func perform(_ k: AgentStatsKey) -> Bool {
        switch k {
        case .back: return back()
        case .up: move(-1)
        case .down: move(1)
        case .drill: drillSelected()
        }
        return true
    }
}

/// #2349 R4: one plain sentence per metric, keyed by the title the view draws (a column header, a KPI tile, a waste line,
/// a section header, a workers column). The view shows it as the tooltip and the accessibility help of that title; a
/// title shared by a column and a tile (Points, Spend, PRs merged, QA return, Compactions) means the same there.
enum AgentStatsHints {
    static let table: [String: String] = [
        // sections
        AgentStatsTable.summaryTitle: "This view's totals for the chosen time window.",
        AgentStatsTable.burnTitle: "Points burned per day (per hour for Today), one colour per group or session; the eight largest are named, the rest are Other.",
        "Groups": "Each sidebar group's numbers; Ungrouped and Unattributed come last, dimmed.",
        "Sessions": "Each session's numbers in this window; click a row or press Return to open it.",
        "Session": "This session's numbers in this window.",
        "Account mix": "Which accounts this session's points were spent on.",
        "Weekly resets": "When each account's weekly limit starts over, with the projected use by then.",
        "Workers by tier": "Workers grouped by model and effort: how many ran, what they cost and how their reviews went.",
        "Waste": "Spend that bought little: compactions, cache rewrites after a pause, oversized workers and courtesy-only messages.",
        // the comparison table's columns
        "Name": "The group, session or account; click a row or press Return to open it.",
        "Points": "Usage points burned in the whole window; 100 points is one account's weekly limit.",
        "Spend": "Cost in dollars at list price, the main session plus its workers.",
        "Worker spend": "Cost in dollars at list price of the workers at this tier.",
        "Closed": "Ledger entries closed in the window; only sessions linked to a ledger project have them.",
        "PRs merged": "Pull requests merged in the window, from the linked ledger project.",
        "Pts / entry": "Points burned for each closed ledger entry; lower is cheaper work.",
        "Of capacity": "These points as a share of one week's capacity (100 points per account).",
        "QA return": "Defects QA found for each $100 spent on QA sessions.",
        "Compactions": "How many times the context was compacted, and those turns' share of spend; each one re-reads the conversation.",
        "Idle rewrites": "Dollars spent rewriting the prompt cache after a pause long enough for it to expire.",
        // the summary tiles (Points, Spend, PRs merged and QA return above)
        "Week used": "Points used in each account's current reset week, out of 100 per account.",
        "Week used (all accounts)": "Points used in each account's current reset week across all accounts, not only this group.",
        "Entries closed": "Ledger entries closed in the window; only sessions linked to a ledger project have them.",
        "Points per entry": "Points burned for each closed ledger entry; lower is cheaper work.",
        // the waste lines (Compactions above)
        "Cache rewrites after idle gaps": "Dollars spent rewriting the prompt cache after a pause long enough for it to expire, and their share of spend.",
        "Workers past 200k peak context": "Workers whose context grew past 200k tokens, where every turn costs more.",
        "Courtesy-only messages": "Messages that only acknowledged or thanked, each still a paid turn.",
        // the workers list and the row's share bar
        "Tier": "The model and effort a worker ran with.",
        "Runs": "Workers started at this tier in the window.",
        "Reviews": "Review verdicts on work done at this tier: passed and failed.",
        shareBar: "This row's share of the points of the rows above it (Ungrouped and Unattributed not counted).",
    ]
    /// The key of the bar under each row's name (not a drawn title).
    static let shareBar = "Share bar"

    static func of(_ title: String) -> String? { table[title] }
}
