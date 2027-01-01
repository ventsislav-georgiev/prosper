import Combine
import Foundation
import ProsperDCH
import ProsperEngineKernel

// #2912 (#2900): the agents map's model: where a session's tile is, how big its drop is, and its words. The parts are plain
// values, checked without a window; AgentMapModel at the end puts them together for as long as the map is open.
// AgentMapView draws it; AgentWindowModel.openMap opens it over the Agent Sessions window (#2905). The numbers come from the
// pool as plain values (AgentMapPool).

/// #3294: the other Mac a session is on, as its row in the sidebar names it.
struct AgentMapMac: Equatable, Sendable {
    /// As dch writes it; drawn and said only through OutsideText (`words`, the badge).
    let host: String
    /// The badge's name.
    let name: String
    /// The row's word while that Mac does not answer; nil: it does.
    var stale: String?

    var words: String { AgentSidebarRowView.hostWords(host) }
}

/// One session as the map takes it.
struct AgentMapRow: Equatable, Sendable {
    var key: AgentSessionKey
    /// The agent's own session id; "" when dch gave none.
    var sessionID = ""
    /// "claude", "codex", or "" for a shell.
    var harness = ""
    /// The session group's id; "" is the main list.
    var group = ""
    var title: String
    /// nil: another Mac that did not say, or does not answer.
    var state: AgentState?
    var fresh = true
    var questions = 0
    /// Known to go through the Account Pool; false also when nobody knows.
    var isPooled = false
    /// #3227: what dch says it used; nil: dch does not say. Its counts are weighed in ProsperAgentPool and never read here.
    var usage: DchListRow.Usage? = nil
    /// #3294: nil: this Mac.
    var mac: AgentMapMac? = nil

    /// What its use is kept under: the agent's session id, else (Codex: dch gives none) its place in the list, with a NUL,
    /// which no session id has. #3294: of another Mac always that place, whose dir is "@" and the host: never one here.
    var useID: String { sessionID.isEmpty ? key.dir + "\u{0}" + key.name : sessionID }

    /// The sidebar's list in the map's order: the main list, then its groups in their order, by name inside each; a block
    /// right after its agent. "Needs you" is no group here: a session would change its place with its state.
    /// #3294: `remote`, the sidebar's rows of other Macs, each where it stands there: by name among the sessions here, then the
    /// groups only other Macs have, then those whose Mac does not say the group. `names`: AgentSidebar.hostNames.
    static func list(_ sessions: [AgentSession], groups: [SessionGroup], blocks: Bool = false, remote: [AgentSidebar.Remote] = [],
                     remoteHosts: [AgentRemoteList.Host] = [], groupTabs: Bool = true, names: [String: String] = [:],
                     isPooled: (AgentSession) -> Bool = { _ in false }) -> [AgentMapRow] {
        let here = sessions.filter { $0.key.remoteHost == nil }
        let (rest, children): ([AgentSession], [AgentSessionKey: [AgentSession]]) = blocks ? AgentSidebar.nested(here) : (here, [:])
        let split = AgentIsland.split(AgentIsland.sorted(rest, by: .name), groups: groups)
        func rows(_ list: [AgentSession], _ group: String) -> [AgentMapRow] {
            list.flatMap { [$0] + (children[$0.key] ?? []) }.map { s in
                AgentMapRow(key: s.key, sessionID: s.claudeSessionID ?? "", harness: harness(s), group: group,
                            title: OutsideText.shown(blocks ? AgentSidebar.blockTitle(s) : s.title, max: 120), state: s.state,
                            fresh: s.fresh, questions: max(0, s.questions ?? 0), isPooled: isPooled(s), usage: s.usage)
            }
        }
        guard !remote.isEmpty else { return rows(split.primary, "") + split.groups.flatMap { rows($0.sessions, $0.group.id) } }
        let (farRest, farChildren) = blocks ? AgentSidebar.nested(remote) : (remote, [:])
        let places = AgentSidebar.placed(farRest, groups: groups, hosts: remoteHosts, groupTabs: groupTabs, needsFirst: false)
        func farRows(_ r: AgentSidebar.Remote, _ group: String) -> [AgentMapRow] {
            let agent = AgentSidebar.row(r, names: names)
            let under = (farChildren[AgentSidebar.key(r)] ?? []).map { AgentSidebar.child(AgentSidebar.row($0, names: names), ofFar: agent.title) }
                .sorted { AgentSidebar.inOrder($0, $1, by: .name) }
            return ([agent] + under).compactMap { far($0, group) }
        }
        // AgentSidebar.inOrder's order by name.
        func mixed(_ here: [AgentSession], _ there: [AgentSidebar.Remote], _ group: String) -> [AgentMapRow] {
            var all: [(title: String, key: AgentSessionKey, rows: [AgentMapRow])] = here.map { ($0.title, $0.key, rows([$0], group)) }
            all += there.map { ($0.title, AgentSidebar.key($0), farRows($0, group)) }
            all.sort { a, b in
                let c = a.title.localizedStandardCompare(b.title)
                return c == .orderedSame ? (a.key.name, a.key.dir) < (b.key.name, b.key.dir) : c == .orderedAscending
            }
            return all.flatMap { $0.rows }
        }
        var out = mixed(split.primary, places.sessions, "")
        for (i, g) in split.groups.enumerated() { out += mixed(g.sessions, places.here[i] ?? [], g.group.id) }
        for g in places.groups { out += mixed([], g.rows, AgentSidebar.farGroupFold(g.name)) }
        return out + mixed([], places.other, noGroupSaid)
    }

    /// #3294: the group of a session whose Mac does not say one; `AgentSidebar.isFarGroup` too.
    static let noGroupSaid = AgentSidebar.farGroupFold("")

    private static func far(_ row: AgentSidebar.Row, _ group: String) -> AgentMapRow? {
        guard let r = row.remote else { return nil }
        return AgentMapRow(key: AgentSidebar.key(r), harness: row.agentKind.map(harness) ?? "", group: group,
                           title: OutsideText.shown(row.title, max: 120), state: row.state, fresh: !r.stale, questions: row.questions,
                           usage: r.stale ? nil : r.usage,   // what it used was of then, as its counts
                           mac: AgentMapMac(host: r.host, name: row.hostName ?? AgentSidebar.shortHost(r.host), stale: r.stale ? row.detail : nil))
    }

    private static func harness(_ s: AgentSession) -> String { AgentSidebar.AgentKind.of(s).map(harness) ?? "" }
    private static func harness(_ kind: AgentSidebar.AgentKind) -> String {
        switch kind {
        case .claude: "claude"
        case .codex: "codex"
        }
    }
}

// MARK: - Slots

/// Which slot each session has. A slot is a place in reading order; its row and column never change while it is held.
struct AgentMapSlots: Equatable {
    /// nil: an empty slot.
    private(set) var keys: [AgentSessionKey?] = []
    private(set) var columns = 1
    /// Counts up with every session seen, so that all can be put in order again.
    private var seen: [AgentSessionKey: Int] = [:]
    private var next = 0
    private var group: [AgentSessionKey: String] = [:]
    private var groups: [String] = []

    /// The columns of a map laid out for `count` sessions: up to four in one row, then wider than high (8: 4 by 2, 40: 8 by 5).
    static func columns(for count: Int) -> Int {
        guard count > 4 else { return max(1, count) }
        var c = 4
        while c * c * 5 < count * 8 { c += 1 }
        return c
    }

    /// The list as it is now. All move once when a session changed its group, the groups changed their order, or a quarter
    /// of the slots are empty; else a held slot stays, and a new session takes the first free one (one that a session left,
    /// or the next at the end). #3294: groups that only other Macs have move nobody: their word comes late and again.
    mutating func take(_ rows: [AgentMapRow]) {
        var held = Set<AgentSessionKey>()
        let rows = rows.filter { held.insert($0.key).inserted }   // a key given twice counts once
        var order: [String] = []
        for r in rows where !order.contains(r.group) { order.append(r.group) }
        func isFar(_ g: String?) -> Bool { g.map(AgentSidebar.isFarGroup) ?? false }
        let moved = rows.contains { r in !isFar(r.group) && !isFar(group[r.key]) && group[r.key].map { $0 != r.group } ?? false }
            || groups.filter { !isFar($0) && order.contains($0) } != order.filter { !isFar($0) && groups.contains($0) }
        for i in keys.indices { if let k = keys[i], !held.contains(k) { keys[i] = nil } }
        seen = seen.filter { held.contains($0.key) }
        for r in rows where seen[r.key] == nil {
            seen[r.key] = next
            next += 1
            if let free = keys.firstIndex(where: { $0 == nil }) { keys[free] = r.key } else { keys.append(r.key) }
        }
        group = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0.group) })
        let first = groups.isEmpty
        groups = order
        let empty = keys.count - rows.count
        if first || moved || empty * 4 >= max(1, keys.count) {
            let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            keys = rows.sorted { (rank[$0.group] ?? 0, seen[$0.key] ?? 0) < (rank[$1.group] ?? 0, seen[$1.key] ?? 0) }.map(\.key)
            columns = Self.columns(for: keys.count)
        } else if keys.count > columns {
            // More rows, not more columns, so that nobody moves. One row alone may still grow to four.
            columns = max(columns, min(4, keys.count))
        }
    }
}

/// The slots' places for a size of the view. `scale` is the UI size.
struct AgentMapGrid: Equatable {
    static let least = CGSize(width: 104, height: 84), most: CGFloat = 320, gapBase: CGFloat = 10

    let columns: Int, rows: Int
    let slot: CGSize
    let gap: CGFloat
    let size: CGSize

    /// Fewer columns than asked for only when the view is too narrow for them at the least width.
    init(slots: Int, columns: Int, in size: CGSize, scale: CGFloat = 1) {
        let gap = Self.gapBase * scale, least = CGSize(width: Self.least.width * scale, height: Self.least.height * scale)
        let width = size.width.isFinite ? max(0, size.width) : 0, height = size.height.isFinite ? max(0, size.height) : 0
        let fit = max(1, Int(min(1000, (width + gap) / (least.width + gap))))
        let c = min(max(1, columns), fit), r = max(1, (max(0, slots) + c - 1) / c)
        func side(_ whole: CGFloat, _ n: Int, _ least: CGFloat) -> CGFloat {
            min(Self.most * scale, max(least, ((whole - gap * CGFloat(n - 1)) / CGFloat(n)).rounded(.down)))
        }
        self.columns = c
        self.rows = r
        self.gap = gap
        self.size = CGSize(width: width, height: height)
        slot = CGSize(width: side(width, c, least.width), height: side(height, r, least.height))
    }

    var content: CGSize {
        CGSize(width: slot.width * CGFloat(columns) + gap * CGFloat(columns - 1), height: slot.height * CGFloat(rows) + gap * CGFloat(rows - 1))
    }
    var scrolls: Bool { content.height > size.height || content.width > size.width }

    /// The slot's place: in the middle from side to side, from the top down.
    func frame(_ i: Int) -> CGRect {
        CGRect(x: max(0, (size.width - content.width) / 2).rounded(.down) + CGFloat(i % columns) * (slot.width + gap),
               y: CGFloat(i / columns) * (slot.height + gap), width: slot.width, height: slot.height)
    }
}

enum AgentMapArrow: CaseIterable, Sendable {
    case left, right, up, down

    /// The slot an arrow goes to from `from` (nil: none is selected, so the first taken one). `taken` says which slots hold a
    /// session; empty ones are passed over. Left and right stay in their row. Up and down go to the nearest taken slot of
    /// the next row that has one. At an edge it stays; nil only on an empty map.
    func next(from: Int?, taken: [Bool], columns: Int) -> Int? {
        let columns = max(1, columns)
        guard let from, taken.indices.contains(from) else { return taken.firstIndex(of: true) }
        let row = from / columns, column = from % columns
        func slots(_ r: Int) -> [Int] { (r * columns..<min((r + 1) * columns, taken.count)).filter { taken[$0] } }
        let to: Int? = switch self {
        case .left: slots(row).last { $0 < from }
        case .right: slots(row).first { $0 > from }
        case .up: (0..<row).reversed().lazy.map(slots).first { !$0.isEmpty }.flatMap { near($0, column, columns) }
        case .down: ((row + 1)..<max(row + 1, (taken.count + columns - 1) / columns)).lazy.map(slots).first { !$0.isEmpty }
            .flatMap { near($0, column, columns) }
        }
        return to ?? (taken[from] ? from : taken.firstIndex(of: true))
    }

    private func near(_ slots: [Int], _ column: Int, _ columns: Int) -> Int? {
        slots.min { (abs($0 % columns - column), $0) < (abs($1 % columns - column), $1) }
    }
}

// MARK: - Drops

/// How much of its slot's room each drop fills (0 to 1, as an area). The largest share fills it, and a session with no use
/// today has the least. A drop changes at most every `every` seconds, and only by more than `step` of the slot.
struct AgentMapDrops: Equatable {
    static let least = 0.16, step = 0.05, every: TimeInterval = 10

    private struct Drop: Equatable { var area: Double, at: TimeInterval }
    private var drops: [AgentSessionKey: Drop] = [:]

    /// nil: no number, so no drop but the ring of one fixed size.
    func area(_ key: AgentSessionKey) -> Double? { drops[key]?.area }

    static func area(_ share: Double, largest: Double) -> Double {
        guard share.isFinite, largest.isFinite, share > 0, largest > 0 else { return least }
        return 1 - (1 - least) * (1 - min(1, share / largest))
    }

    /// `now` is the time the numbers were asked for. `newOnly`: the drops there are stay, only missing ones are made.
    mutating func take(_ use: [AgentSessionKey: AgentMapUse], now: TimeInterval, newOnly: Bool = false) {
        let largest = use.values.compactMap { if case .share(let s) = $0, s.isFinite { s } else { nil } }.max() ?? 0
        var new: [AgentSessionKey: Drop] = [:]
        for (key, u) in use {
            let area: Double
            switch u {
            case .notKnown: continue
            case .noUseToday: area = Self.least
            case .share(let s): area = Self.area(s, largest: largest)
            }
            // A clock set back must not hold a drop for good.
            // Two asks are `every` apart, less what the timer's clock and this one differ by.
            if let old = drops[key], newOnly || abs(area - old.area) <= Self.step || (now - old.at < Self.every - 0.05 && now >= old.at) {
                new[key] = old
            } else {
                new[key] = Drop(area: area, at: now)
            }
        }
        drops = new
    }
}

// MARK: - Words

enum AgentMapWords {
    static let title = "Agents map"
    static let notFresh = "Not up to date"
    static let notKnownYet = "Not known yet"
    static let empty = "No agent sessions on this Mac."
    static let poolOff = "The Account Pool is off, so plan limits are not known."
    static let noAccounts = "Add an account in the Account Pool to see its plan limits here."

    /// 0 to 1 as a whole percent; under 1 and over 99 are never rounded to none and all. nil: nothing of it, or no number.
    private static func percent(_ part: Double) -> (under: Bool, n: Int)? {
        guard part.isFinite, part > 0 else { return nil }
        if part < 0.01 { return (true, 1) }
        return (false, part >= 1 ? 100 : min(99, Int((part * 100).rounded())))
    }

    /// `short`: for a narrow slot.
    static func use(_ use: AgentMapUse, short: Bool = false, spoken: Bool = false) -> String {
        switch use {
        case .notKnown: return "Use not known"
        case .noUseToday: return "No use today"
        case .share(let s):
            guard let p = percent(s) else { return "No use today" }
            let n = (p.under ? "Under " : "") + "\(p.n)" + (spoken ? " percent" : "%")
            return short ? (p.under ? n : n + " of use") : n + " of the use seen today"
        }
    }

    /// #3225: under a tile's name and use when the pool counted it. Not of dch's count: that one goes on over /clear.
    static let byConversation = "Counts the current conversation and starts again after /clear."
    static func help(_ t: AgentMapTile) -> String {
        [t.title, t.mac?.stale, use(t.use), t.byConversation ? byConversation : nil, t.mac?.words].compactMap { $0 }.joined(separator: "\n")
    }
    /// #3225: what a press on a level does; the pointer's help and VoiceOver's.
    static let opensLimits = "Opens the plan limits of each account."

    static func questions(_ n: Int) -> String? { n > 0 ? "\(n) question\(n == 1 ? "" : "s")" : nil }
    static func badge(_ n: Int) -> String? { n > 0 ? (n > 99 ? "99+" : "\(n)") : nil }

    /// What VoiceOver reads for one tile: "api, Needs input, 2 questions, 38 percent of the use seen today".
    static func spoken(_ t: AgentMapTile) -> String {
        [t.title, state(t), questions(t.questions), lower(use(t.use, spoken: true)), t.fresh ? nil : lower(notFresh), t.mac?.words]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// #3294: nil: its Mac did not say, and the sidebar says nothing either.
    static func state(_ t: AgentMapTile) -> String? { t.state?.label ?? t.mac?.stale }

    private static func lower(_ s: String) -> String { s.prefix(1).lowercased() + s.dropFirst() }

    static func summary(_ tiles: [AgentMapTile]) -> String {
        let n = tiles.count, waiting = tiles.filter { $0.state == .blocked }.count
        return "\(n) session\(n == 1 ? "" : "s")" + (waiting > 0 ? ", \(waiting) need\(waiting == 1 ? "s" : "") input" : "") + "."
    }
    static let legend = "Bigger = more of the use seen today."
    static let useIsOld = "Use could not be read again, so it may be old."

    /// "Week: 62% free", or "Not known yet".
    static func week(_ l: AgentMapLevel) -> String {
        guard let free = l.free, free.isFinite else { return notKnownYet }
        guard let p = percent(free) else { return "Week: 0% free" }
        return "Week: " + (p.under ? "under " : "") + "\(p.n)% free"
    }
    /// "4 of 5 accounts known"; nil when none is (then the week says so).
    static func accounts(_ l: AgentMapLevel) -> String? {
        l.free == nil ? nil : "\(l.known) of \(l.accounts) account\(l.accounts == 1 ? "" : "s") known"
    }
    /// "read 3 h ago"; nil for one hour or less.
    static func age(_ l: AgentMapLevel) -> String? {
        guard l.free != nil, let age = l.age, age.isFinite, age > 3600 else { return nil }
        let hours = Int(min(age, 1e9) / 3600)
        return hours < 48 ? "read \(hours) h ago" : "read \(hours / 24) days ago"
    }
    /// The whole level: "Week: 62% free, 4 of 5 accounts known, read 3 h ago".
    static func level(_ l: AgentMapLevel) -> String { [week(l), accounts(l), age(l)].compactMap { $0 }.joined(separator: ", ") }
    /// What VoiceOver reads for a vessel. One text: a label and a value apart did not both reach the accessibility tree.
    static func spoken(_ l: AgentMapLevel) -> String { l.title + ", " + level(l) }
}

// MARK: - The model

struct AgentMapTile: Equatable, Identifiable {
    let key: AgentSessionKey
    let slot: Int
    let title: String
    let state: AgentState?
    let fresh: Bool
    let questions: Int
    let use: AgentMapUse
    /// The drop's part of its room; nil: no number.
    let area: Double?
    /// #3225: the use is known and is that of its conversation alone.
    var byConversation = false
    /// #3294: nil: this Mac.
    var mac: AgentMapMac? = nil
    var id: AgentSessionKey { key }
}

/// One open reader of the use per session. Whoever holds it keeps the read alive.
struct AgentMapReader {
    let read: @MainActor (_ sessions: [AgentMapSession], _ now: Double) -> Task<AgentMapUseAnswer?, Never>
    let close: @MainActor () -> Void
}

extension AgentMapReader {
    init(_ source: AgentMapUseSource) {
        self.init(read: { source.read($0, now: $1) }, close: { source.close() })
    }
}

/// The pool as the map sees it.
struct AgentMapPool {
    let open: @MainActor () -> AgentMapReader
    let levels: @MainActor (_ now: Double) -> [AgentMapLevel]
    /// #3225: the plan limits of one kind of agent, from memory; nil: it has no account.
    var limits: @MainActor (_ harness: String, _ now: Double) -> AgentPlanLimits? = { _, _ in nil }
    /// The last hour's samples behind "at this pace", read once for each opening of the limits, as the plan usage line does.
    var pace: @MainActor (_ now: Double) async -> [String: [String: [AgentPlanLimits.PaceSample]]] = { _ in [:] }
}

/// The map while it is open. `open`, `update` with each new list, `setShown` as the window is seen or not, `close`.
/// While closed it holds nothing; while closed or hidden it has no timer and starts no read. After `close` it can open again.
@MainActor
final class AgentMapModel: ObservableObject {
    /// What is drawn, set as one so that one change is one drawing.
    struct Shown: Equatable {
        var tiles: [AgentMapTile] = []
        var slots = 0, columns = 1
        var levels: [AgentMapLevel] = []
        var poolIsOff = false
        /// The newest read of the use failed: these numbers are from the one before.
        var useIsOld = false
    }

    @Published private(set) var shown = Shown()
    @Published private(set) var selected: AgentSessionKey?
    /// #3225: the plan limits open at one vessel.
    struct Limits: Equatable { var harness: String, value: AgentPlanLimits }
    @Published private(set) var limits: Limits?
    /// The level Tab is on: Return opens its limits, not the selected session.
    private(set) var levelInFocus: String?
    var limitsClick = PopoverClick()
    /// Opens the Account Pool's page in Settings, a link in the limits.
    var settings: () -> Void = {}
    private(set) var isOpen = false
    private(set) var isShown = false
    /// #2906: says whether the levels may move; there only while the map is open.
    private(set) var motion: AgentMapMotion?
    /// The grid's room, told by the view; the arrows go by it.
    var size = CGSize.zero

    private let pool: @MainActor () -> AgentMapPool?
    private let power: AgentMapPower
    private let now: @MainActor () -> TimeInterval
    private let after: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> AnyCancellable
    private var rows: [AgentMapRow] = []
    private var slots = AgentMapSlots()
    private var drops = AgentMapDrops()
    private var use: [String: AgentMapUse] = [:]
    private var byConversation: Set<String> = []
    private var pace: [String: [String: [AgentPlanLimits.PaceSample]]]?
    private var paceTask: Task<Void, Never>?
    /// Kept from the first ask to the close: letting go of it stops its read.
    private var reader: AgentMapReader?
    private var reading: Task<Void, Never>?
    private var timer: AnyCancellable?
    private var asked: TimeInterval?
    /// One more with each opening and closing, so that an answer can see that its map is gone.
    private var turn = 0

    /// `pool` is asked at each read, nil while the pool is off. `now` and `after` (runs once after a delay, until its
    /// answer is let go of) are the tests' clock; `power` is what the levels' motion asks.
    init(pool: @escaping @MainActor () -> AgentMapPool? = { AgentMapPool.current() },
         power: AgentMapPower = .system,
         now: @escaping @MainActor () -> TimeInterval = { Date().timeIntervalSince1970 },
         after: @escaping @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> AnyCancellable = AgentMapModel.timer) {
        self.pool = pool
        self.power = power
        self.now = now
        self.after = after
    }

    static func timer(_ delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let t = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { fire() } }
        t.tolerance = delay / 10
        RunLoop.main.add(t, forMode: .common)
        return AnyCancellable { t.invalidate() }
    }

    func open(_ rows: [AgentMapRow], shown: Bool = true) {
        close()
        isOpen = true
        isShown = shown
        let motion = AgentMapMotion()
        motion.start(shown: shown, power: power)
        self.motion = motion
        self.rows = rows
        slots.take(rows)
        publish()
        ask()
    }

    /// The list changed. No read: a new session's use comes with the next one. One whose number is known already, as only its
    /// key changed, has its drop at once.
    func update(_ rows: [AgentMapRow]) {
        guard isOpen, rows != self.rows else { return }
        // #3595: one that is known to go through the pool only now: what the pool says of it is asked at once, or right after
        // the read under way.
        let pooled = Set(self.rows.filter(\.isPooled).map(\.key))
        if rows.contains(where: { $0.isPooled && !pooled.contains($0.key) }) { asked = nil }
        defer { if asked == nil { schedule() } }
        self.rows = rows
        slots.take(rows)
        drops.take(useByKey, now: asked ?? now(), newOnly: true)
        publish()
    }

    /// Whether the person can see the map. Hidden: no timer and no new read. Seen again: a read at once if one is due.
    func setShown(_ on: Bool) {
        guard isOpen, on != isShown else { return }
        isShown = on
        motion?.setShown(on)
        if !on { closeLimits() }   // they go with the window, as the plan usage line's
        schedule()
    }

    // MARK: The limits at a vessel (#3225)

    /// A press on a level: its limits open (another's close), or close if they are open.
    func toggleLimits(_ harness: String) {
        let wasOpen = limits?.harness == harness
        closeLimits()
        guard !wasOpen, !limitsClick.closed(harness), isOpen, isShown, let pool = pool(), let value = pool.limits(harness, now()) else { return }
        limits = Limits(harness: harness, value: value)
        paceTask = Task { [weak self, time = now()] in
            let got = await pool.pace(time)
            guard !Task.isCancelled, let self else { return }   // closed meanwhile
            self.pace = got
            self.readLimits(self.pool())
        }
    }

    /// `harness`: their popover says that it closed, perhaps late: only if they are this level's.
    func closeLimits(_ harness: String? = nil) {
        guard let open = limits, harness == nil || harness == open.harness else { return }
        if let harness { limitsClick.closes(harness) }
        limits = nil
        paceTask?.cancel()
        paceTask = nil
        pace = nil
    }

    /// The link in the limits: they close, then the page opens.
    func openSettings() {
        closeLimits()
        settings()
    }

    /// Open ones anew, from memory. An account, or the whole pool, may be gone.
    private func readLimits(_ pool: AgentMapPool?) {
        guard let open = limits else { return }
        let time = now()
        guard let value = pool?.limits(open.harness, time) else { return closeLimits() }
        let new = Limits(harness: open.harness, value: pace.map { value.withPace($0, now: time) } ?? value)
        if new != open { limits = new }
    }

    func focusLevel(_ harness: String, _ on: Bool) {
        if on { levelInFocus = harness } else if levelInFocus == harness { levelInFocus = nil }
    }

    func close() {
        turn += 1
        isOpen = false
        isShown = false
        closeLimits()
        levelInFocus = nil
        motion?.stop()   // a view may hold it a little longer
        motion = nil
        timer = nil
        reading?.cancel()
        reading = nil
        reader?.close()
        reader = nil
        asked = nil
        rows = []
        use = [:]
        byConversation = []
        slots = AgentMapSlots()
        drops = AgentMapDrops()
        selected = nil
        if shown != Shown() { shown = Shown() }
    }

    /// The tile the arrows are on. Return: `selected` is the session to open.
    func move(_ arrow: AgentMapArrow) {
        levelInFocus = nil   // Return is for the tile now
        var at: [AgentSessionKey?] = Array(repeating: nil, count: shown.slots)
        for t in shown.tiles where at.indices.contains(t.slot) { at[t.slot] = t.key }
        let to = arrow.next(from: selected.flatMap { at.firstIndex(of: $0) }, taken: at.map { $0 != nil }, columns: grid(in: size).columns)
        select(to.flatMap { at[$0] })
    }

    func select(_ key: AgentSessionKey?) { if key != selected { selected = key } }

    /// #3226: a tile's menu opens: open limits close, and the tile is the selected one (Return is for it now).
    func menuOpens(_ key: AgentSessionKey) {
        guard isOpen, shown.tiles.contains(where: { $0.key == key }) else { return }
        closeLimits()
        levelInFocus = nil
        select(key)
    }

    func grid(in size: CGSize) -> AgentMapGrid {
        AgentMapGrid(slots: shown.slots, columns: shown.columns, in: size, scale: ThemeRuntime.scale)
    }

    // MARK: Reads

    /// The next read when it is due, at once if it is already. Also ends the timer when there is nothing to wait for.
    private func schedule() {
        timer = nil
        guard isOpen, isShown, reading == nil else { return }
        // A clock set back must not put the next read off by more than the usual wait.
        let wait = asked.map { min(AgentMapDrops.every, $0 + AgentMapDrops.every - now()) } ?? 0
        guard wait > 0 else { return ask() }
        timer = after(wait) { [weak self] in self?.ask() }
    }

    private func ask() {
        timer = nil
        guard isOpen, isShown, reading == nil else { return }
        let time = now()
        asked = time
        guard let pool = pool() else {
            // Off, or turned off while the map is open: nothing of the pool is known any more, only what dch says of each
            // session (#3227). Asked again, as it can come back on.
            reader?.close()
            reader = nil
            use = AgentMapUseSource.use(askable, reading: nil, pinned: [])
            byConversation = []
            closeLimits()
            drops.take(useByKey, now: time)
            publish { $0.poolIsOff = true; $0.levels = []; $0.useIsOld = false }
            return schedule()
        }
        let reader = self.reader ?? pool.open()
        self.reader = reader
        publish { $0.poolIsOff = false; $0.levels = pool.levels(time) }
        readLimits(pool)
        let answer = reader.read(askable, time)
        let turn = self.turn
        reading = Task { [weak self] in
            let got = await answer.value
            self?.land(got, turn)
        }
    }

    /// The sessions whose use somebody may know: one with an id (the pool), or with a word of dch's. #3595: or one that is known
    /// to go through the pool: dch may have no id for a Claude nobody talked to yet.
    private var askable: [AgentMapSession] {
        rows.filter { !$0.sessionID.isEmpty || $0.usage != nil || $0.isPooled }.map {
            AgentMapSession(id: $0.useID, harness: $0.harness, isPooled: $0.isPooled, usage: $0.usage)
        }
    }

    private func land(_ answer: AgentMapUseAnswer?, _ turn: Int) {
        guard isOpen, turn == self.turn else { return }   // closed, or closed and opened again, while it was read
        reading = nil
        if let answer {
            use = answer.use
            byConversation = answer.byConversation
            // The time of the ask: a slow first read must not hold its drops through the second.
            drops.take(useByKey, now: asked ?? now())
            publish { $0.useIsOld = answer.isOld }
        }
        schedule()
    }

    private var useByKey: [AgentSessionKey: AgentMapUse] { Dictionary(rows.map { ($0.key, use(of: $0)) }, uniquingKeysWith: { a, _ in a }) }

    /// #3294: of a Mac that does not answer: not known, at once.
    private func use(of row: AgentMapRow) -> AgentMapUse { row.mac?.stale == nil ? use[row.useID] ?? .notKnown : .notKnown }

    private func publish(_ change: (inout Shown) -> Void = { _ in }) {
        var new = shown
        let place = Dictionary(uniqueKeysWithValues: slots.keys.enumerated().compactMap { i, k in k.map { ($0, i) } })
        let byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        new.tiles = place.sorted { $0.value < $1.value }.compactMap { key, slot in
            guard let r = byKey[key] else { return nil }
            // A drop only with a number: a session that has a new id (/clear) loses the old one's at once.
            let u = use(of: r)
            return AgentMapTile(key: key, slot: slot, title: r.title, state: r.state, fresh: r.fresh, questions: r.questions, use: u,
                                area: u == .notKnown ? nil : drops.area(key),
                                byConversation: u != .notKnown && byConversation.contains(r.useID), mac: r.mac)
        }
        new.slots = slots.keys.count
        new.columns = slots.columns
        change(&new)
        if new != shown { shown = new }
        if let selected, place[selected] == nil { self.selected = nil }
        if let h = levelInFocus, !new.levels.contains(where: { $0.harness == h }) { levelInFocus = nil }
    }
}
