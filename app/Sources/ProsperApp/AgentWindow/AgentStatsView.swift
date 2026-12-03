import Charts
import SwiftUI

// #2303: the full-window Stats view (AgentStats.swift has its model). It covers the sidebar and the panes while open; the
// window chrome stays. One skeleton at every level: the KPI strip, the burn chart, the comparison table.

struct AgentStatsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var stats: AgentStatsModel
    let close: () -> Void
    /// Tests: counts this body's runs.
    static var bodyProbe: (() -> Void)?
    /// #2342 tests: Stats' own isEnabled (nil in the product: no probe is built).
    static var enabledProbe: ((Bool) -> Void)?

    var body: some View {
        let _ = Self.bodyProbe?()
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Neon.stroke).frame(height: 1)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsBackground())
        .background { if let probe = Self.enabledProbe { EnabledProbe(report: probe) } }   // tests only
    }

    // MARK: top bar

    var topBar: some View {
        HStack(spacing: sz(8)) {
            Button { if !stats.back() { close() } } label: {
                Image(systemName: "chevron.left").font(Neon.font(12, weight: .semibold))
            }
            .buttonStyle(.plain).foregroundStyle(Neon.textPrimary)
            .help("Back (Esc)")
            .accessibilityLabel("Back")
            let crumbs = stats.level.crumbs(named: stats.displayName)
            ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                if i > 0 { Image(systemName: "chevron.right").font(Neon.font(9)).foregroundStyle(Neon.textSecondary) }
                Button { stats.open(c.level) } label: {
                    Text(verbatim: OutsideText.shown(c.title, max: 60)).font(Neon.font(12.5, weight: i == crumbs.count - 1 ? .semibold : .regular))
                        .foregroundStyle(i == crumbs.count - 1 ? Neon.textPrimary : Neon.textSecondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: sz(8))
            Picker("Window", selection: Binding(get: { stats.window }, set: { stats.setWindow($0) })) {
                ForEach(AgentStatsWindow.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        // the window's buttons sit at the top left: the bar starts past them
        .padding(.leading, sz(78)).padding(.trailing, sz(14))
        .padding(.top, AgentSidebarTitleRow.padTop).padding(.bottom, sz(8))
        .background(AgentWindowDragArea())
    }

    // MARK: content

    @ViewBuilder var content: some View {
        switch stats.phase {
        case .loading:
            AgentStatsSkeleton()
        case .failed(let why):
            AgentEmptyState(icon: "chart.bar.xaxis", title: "Stats are unavailable", detail: why)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let d):
            let level = stats.level
            ScrollView {
                VStack(alignment: .leading, spacing: sz(18)) {
                    AgentStatsKPIStrip(kpis: AgentStatsTable.kpis(d, level)).id("kpi")
                    AgentStatsBurnChart(bars: AgentStatsTable.burn(d, level, hourly: stats.window == .today, name: stats.displayName)).id("chart")
                    // h1: each section once, from this level's totals (AgentStatsTable.sections)
                    ForEach(AgentStatsTable.sections(d, level)) { section($0, d).id($0.id) }
                }
                .scrollTargetLayout()
                .padding(sz(18))
            }
            .scrollPosition(id: Binding(get: { stats.scroll[level] }, set: { stats.scroll[level] = $0 }), anchor: .top)
            .id(level)   // each level its own scroll view, so its place comes back with it
        }
    }

    @ViewBuilder func section(_ s: AgentStatsTable.Section, _ d: AgentStatsDoc) -> some View {
        switch s {
        case .table: AgentStatsTableView(stats: stats, rows: stats.rows)
        case .accounts(let t): accounts(t)
        case .noSession: AgentStatsNote("No activity for this session in this window")
        case .resets: AgentStatsResets(resets: AgentStatsTable.resets(d))
        case .workers(let t): AgentStatsWorkers(totals: t)
        case .waste(let lines): AgentStatsWaste(lines: lines)
        }
    }

    /// A session's account mix: each account's points and its share of the session's.
    func accounts(_ t: AgentStatsDoc.Totals) -> some View {
        AgentStatsSection(title: "Account mix") {
            let rows = AgentStatsTable.accounts(t), total = t.points.total ?? 0
            if rows.isEmpty { AgentStatsNote("No points in this window") }
            ForEach(rows) { r in
                HStack {
                    Text(verbatim: r.name).lineLimit(1)
                    Spacer()
                    AgentStatsShareBar(share: total > 0 ? (r.points ?? 0) / total : 0)
                    Text(r.points.map(AgentStatsTable.points) ?? "\u{2014}").monospacedDigit().frame(width: sz(70), alignment: .trailing)
                }
            }
        }
    }
}

struct AgentStatsKPIStrip: View {
    let kpis: [AgentStatsTable.KPI]

    var body: some View {
        HStack(alignment: .top, spacing: sz(12)) {
            ForEach(kpis, id: \.title) { k in
                VStack(alignment: .leading, spacing: sz(3)) {
                    Text(verbatim: k.title).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                    Text(verbatim: k.value).font(Neon.font(22, weight: .semibold)).monospacedDigit().foregroundStyle(Neon.textPrimary)
                    if let d = k.detail { Text(verbatim: d).font(Neon.font(10.5)).foregroundStyle(Neon.textSecondary).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(sz(10))
                .background(RoundedRectangle(cornerRadius: sz(8)).fill(Neon.stroke.opacity(0.35)))
            }
        }
    }
}

struct AgentStatsBurnChart: View {
    let bars: [AgentStatsTable.BurnBar]

    /// #2348 G1: the colour of each key entry, in AgentStatsTable.burnSeries' order; Other is grey. Nine entries at
    /// most, so no colour repeats.
    static let palette: [Color] = [.blue, .green, .orange, .purple, .red, .cyan, .yellow, .pink]
    static func colours(_ parts: [String]) -> [Color] {
        parts.enumerated().map { i, p in p == AgentStatsTable.otherPart ? .gray : palette[i % palette.count] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            Text("Burn").font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            if bars.isEmpty {
                AgentStatsNote("No points burned in this window").frame(height: sz(160))
            } else {
                // #2348 G1/G3/G4: Swift Charts' own legend sat inside the fixed frame: a hundred entries took the plot's
                // height (the y labels stacked) and spilled over the table. Its legend is off; the capped key is a row
                // of its own under the chart, so the plot keeps its height and nothing draws past the frame.
                let s = AgentStatsTable.burnSeries(bars), colours = Self.colours(s.parts)
                Chart(Array(s.bars.enumerated()), id: \.offset) { _, b in
                    BarMark(x: .value("Time", b.x), y: .value("Points", b.points))
                        .foregroundStyle(by: .value("Part", b.part))
                }
                .chartForegroundStyleScale(domain: s.parts, range: colours)
                .chartLegend(.hidden)
                .frame(height: sz(160))
                .clipped()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: sz(150)), spacing: sz(10), alignment: .leading)],
                          alignment: .leading, spacing: sz(4)) {
                    ForEach(Array(zip(s.parts, colours).enumerated()), id: \.offset) { _, e in
                        HStack(spacing: sz(5)) {
                            Circle().fill(e.1).frame(width: sz(7), height: sz(7))
                            Text(verbatim: OutsideText.shown(e.0, max: 60)).lineLimit(1).truncationMode(.middle)
                        }
                        .font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                    }
                }
            }
        }
    }
}

/// The comparison table: sortable headers, tabular digits, a share bar per row, dimmed Ungrouped and Unattributed last.
struct AgentStatsTableView: View {
    @ObservedObject var stats: AgentStatsModel
    let rows: [AgentStatsRow]

    static let numberColumns: [AgentStatsColumn] = [.points, .spend, .closed, .prs, .perClosed, .capacityShare, .compactions, .rewrites]

    /// #2323: the columns these rows show: QA return (after Of capacity) only when a row carries it, so a document
    /// from an older kit draws the table as before.
    static func columns(_ rows: [AgentStatsRow]) -> [AgentStatsColumn] {
        guard rows.contains(where: { $0.qaReturn != nil }), let i = numberColumns.firstIndex(of: .capacityShare) else { return numberColumns }
        var out = numberColumns
        out.insert(.qaReturn, at: i + 1)
        return out
    }

    /// #2325: a row's compactions cell: the count, then its dollars' share of the row's spend when the kit carries them.
    static func compactionsText(_ r: AgentStatsRow) -> String? {
        r.compactions.map { n in String(n) + (r.compactionsShare.map { " \u{00B7} " + AgentStatsTable.percentFine($0) } ?? "") }
    }

    /// The compactions cell's spoken form: nil (no count) leaves the cell as drawn.
    static func compactionsLabel(_ r: AgentStatsRow) -> String? {
        r.compactions.map { n in
            "\(n) compaction" + (n == 1 ? "" : "s") + (r.compactionsShare.map { ", " + AgentStatsTable.percentFine($0) + " of spend" } ?? "")
        }
    }

    /// #2323: a row's QA return as the cell says it, and its spoken form.
    static func qaReturnText(_ r: AgentStatsRow) -> String? { r.qaReturn.map(AgentStatsTable.points) }
    static func qaReturnLabel(_ r: AgentStatsRow) -> String {
        r.qaReturn.map { "QA return " + AgentStatsTable.points($0) + " defects per 100 dollars of QA" } ?? "QA return none"
    }

    var body: some View {
        let parent = rows.filter { !$0.dimmed }.compactMap(\.points).reduce(0, +)
        let qa = Self.columns(rows).contains(.qaReturn)
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                header(.name).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Self.columns(rows), id: \.self) { header($0).frame(width: sz(80), alignment: .trailing) }
            }
            .padding(.vertical, sz(6)).padding(.horizontal, sz(8))
            Rectangle().fill(Neon.stroke).frame(height: 1)
            ForEach(rows) { r in row(r, parent: parent, qa: qa).id(r.id) }
        }
    }

    func header(_ c: AgentStatsColumn) -> some View {
        Button { stats.sort.click(c) } label: {
            HStack(spacing: sz(3)) {
                Text(c.title)
                if stats.sort.column == c { Image(systemName: stats.sort.descending ? "chevron.down" : "chevron.up").font(Neon.font(8)) }
            }
            .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
        }
        .buttonStyle(.plain)
    }

    func row(_ r: AgentStatsRow, parent: Double, qa: Bool) -> some View {
        let selected = stats.selection[stats.level] == r.id
        return HStack(spacing: sz(8)) {
            VStack(alignment: .leading, spacing: sz(3)) {
                HStack(spacing: sz(4)) {
                    Text(verbatim: OutsideText.shown(r.name, max: 80)).lineLimit(1)
                    if let n = r.note { Text(verbatim: n).foregroundStyle(Neon.textSecondary).font(Neon.font(11)) }
                }
                if !r.dimmed, parent > 0 { AgentStatsShareBar(share: (r.points ?? 0) / parent) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            cell(r.points.map(AgentStatsTable.points))
            cell(r.spend.map(AgentStatsTable.usd))
            cell(r.closed.map(String.init))
            cell(r.prs.map(String.init))
            cell(r.perClosed.map(AgentStatsTable.points))
            cell(r.capacityShare.map(AgentStatsTable.percent))
            if qa { cell(Self.qaReturnText(r)).accessibilityLabel(Self.qaReturnLabel(r)) }
            cell(Self.compactionsText(r)).accessibilityLabel(Self.compactionsLabel(r) ?? "\u{2014}")
            cell(r.rewrites.map(AgentStatsTable.usd))
        }
        .font(Neon.font(12.5)).foregroundStyle(Neon.textPrimary)
        .opacity(r.dimmed ? 0.55 : 1)
        .padding(.vertical, sz(6)).padding(.horizontal, sz(8))
        .background(RoundedRectangle(cornerRadius: sz(5)).fill(selected ? Neon.blue.opacity(0.18) : .clear))
        .contentShape(Rectangle())
        .onTapGesture {
            stats.selection[stats.level] = r.id
            stats.drillSelected()
        }
    }

    func cell(_ s: String?) -> some View {
        Text(verbatim: s ?? "\u{2014}").monospacedDigit().frame(width: sz(80), alignment: .trailing)
    }
}

/// #2304: workers by tier: spend by model/effort and review pass/fail per reviewed tier as two bar charts, then each
/// tier's runs, spend and verdicts as read.
struct AgentStatsWorkers: View {
    let totals: AgentStatsDoc.Totals

    var body: some View {
        AgentStatsSection(title: "Workers by tier") {
            if totals.workers.isEmpty {
                AgentStatsNote("No workers in this window")
            } else {
                HStack(alignment: .top, spacing: sz(18)) {
                    chart("Spend", AgentStatsTable.tierSpend(totals), empty: "No worker spend")
                    chart("Reviews", AgentStatsTable.tierReviews(totals), empty: "No reviews")
                }
            }
            ForEach(AgentStatsTable.workers(totals), id: \.tier) { w in
                HStack {
                    Text(verbatim: w.tier).lineLimit(1)
                    Spacer()
                    Text("\(w.count) run\(w.count == 1 ? "" : "s")").monospacedDigit()
                    Text(w.usd.map(AgentStatsTable.usd) ?? "\u{2014}").monospacedDigit().frame(width: sz(80), alignment: .trailing)
                    Text("\(w.reviews.pass) pass \u{00B7} \(w.reviews.fail) fail").monospacedDigit().foregroundStyle(Neon.textSecondary)
                        .frame(width: sz(120), alignment: .trailing)
                }
            }
        }
    }

    @ViewBuilder func chart(_ title: String, _ bars: [AgentStatsTable.TierBar], empty: String) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text(title).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
            if bars.isEmpty {
                AgentStatsNote(empty).frame(height: sz(140))
            } else {
                Chart(Array(bars.enumerated()), id: \.offset) { _, b in
                    BarMark(x: .value("Tier", b.tier), y: .value(title, b.value))
                        .foregroundStyle(by: .value("Series", b.series))
                }
                .chartLegend(title == "Reviews" ? .visible : .hidden)
                .frame(height: sz(140))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// #2305: the level's waste lines (AgentStatsTable.waste); nothing when the level has no totals.
struct AgentStatsWaste: View {
    let lines: [AgentStatsTable.WasteLine]

    var body: some View {
        if !lines.isEmpty {
            AgentStatsSection(title: "Waste") {
                ForEach(lines, id: \.title) { AgentStatsLine($0.title, $0.value) }
            }
        }
    }
}

/// #2304: each account's next weekly reset, beside the capacity the week-used number is measured against.
struct AgentStatsResets: View {
    let resets: [(label: String, at: String)]

    var body: some View {
        AgentStatsSection(title: "Weekly resets") {
            if resets.isEmpty { AgentStatsNote("No account readings in this window") }
            ForEach(Array(resets.enumerated()), id: \.offset) { _, r in AgentStatsLine(r.label, r.at) }
        }
    }
}

struct AgentStatsShareBar: View {
    let share: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Neon.stroke.opacity(0.5))
                Capsule().fill(Neon.blue).frame(width: g.size.width * min(max(share, 0), 1))
            }
        }
        .frame(width: sz(120), height: sz(3))
        .accessibilityLabel(AgentStatsTable.percent(share) + " of the total")
    }
}

struct AgentStatsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            Text(title).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            content.font(Neon.font(12.5)).foregroundStyle(Neon.textPrimary)
        }
    }
}

struct AgentStatsNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(Neon.font(12)).foregroundStyle(Neon.textSecondary) }
}

struct AgentStatsLine: View {
    let title: String, value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        HStack { Text(title); Spacer(); Text(verbatim: value).monospacedDigit() }
    }
}

/// Loading: the same layout in placeholders, never a number, until the call returns.
struct AgentStatsSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: sz(18)) {
            HStack(spacing: sz(12)) {
                ForEach(0..<5, id: \.self) { _ in block(height: sz(64)).frame(maxWidth: .infinity) }
            }
            block(height: sz(180))
            VStack(spacing: sz(8)) { ForEach(0..<6, id: \.self) { _ in block(height: sz(22)) } }
            Spacer(minLength: 0)
        }
        .padding(sz(18))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityLabel("Loading stats")
    }

    func block(height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: sz(6)).fill(Neon.stroke.opacity(0.35)).frame(height: height)
    }
}
