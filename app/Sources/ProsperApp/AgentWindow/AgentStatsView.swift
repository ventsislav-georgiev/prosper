import Charts
import ProsperEngineKernel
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
                    Text(verbatim: OutsideText.shown(c.title, max: 60)).font(Neon.font(13.5, weight: i == crumbs.count - 1 ? .semibold : .regular))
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
            let level = stats.level, kpis = AgentStatsTable.kpis(d, level)
            ScrollView {
                // #2349 R1: one centred column of titled cards, at most contentMaxWidth wide, so a label and its value
                // never sit at the two edges of a wide window
                VStack(alignment: .leading, spacing: sz(16)) {
                    if !kpis.isEmpty {
                        AgentStatsSection(title: AgentStatsTable.summaryTitle) { AgentStatsKPIStrip(kpis: kpis) }.id("kpi")
                    }
                    AgentStatsSection(title: AgentStatsTable.burnTitle) {
                        AgentStatsBurnChart(bars: AgentStatsTable.burn(d, level, hourly: stats.window == .today, name: stats.displayName))
                    }
                    .id("chart")
                    // h1: each section once, from this level's totals (AgentStatsTable.sections)
                    ForEach(AgentStatsTable.sections(d, level)) { s in
                        AgentStatsSection(title: AgentStatsTable.sectionTitle(s, level)) { section(s, d) }.id(s.id)
                    }
                }
                .scrollTargetLayout()
                .padding(sz(20))
                .frame(maxWidth: sz(Self.contentMaxWidth))
                .frame(maxWidth: .infinity)
            }
            .scrollPosition(id: Binding(get: { stats.scroll[level] }, set: { stats.scroll[level] = $0 }), anchor: .top)
            .id(level)   // each level its own scroll view, so its place comes back with it
        }
    }

    /// #2349 R1: the content column's widest (points at UI scale 1, scaled by sz()).
    static let contentMaxWidth: CGFloat = 960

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

    /// A session's account mix: each account's points and its share of the session's, in a grid sized to its content.
    @ViewBuilder func accounts(_ t: AgentStatsDoc.Totals) -> some View {
        let rows = AgentStatsTable.accounts(t), total = t.points.total ?? 0
        if rows.isEmpty { AgentStatsNote("No points in this window") }
        Grid(alignment: .leading, horizontalSpacing: sz(16), verticalSpacing: sz(6)) {
            ForEach(rows) { r in
                GridRow {
                    Text(verbatim: r.name).lineLimit(1)
                    Text(r.points.map(AgentStatsTable.points) ?? "\u{2014}").monospacedDigit().gridColumnAlignment(.trailing)
                    AgentStatsShareBar(share: total > 0 ? (r.points ?? 0) / total : 0)
                }
            }
        }
    }
}

struct AgentStatsKPIStrip: View {
    let kpis: [AgentStatsTable.KPI]

    var body: some View {
        // #2349 R3: tiles wrap at a readable width instead of squeezing their details into one truncated line
        LazyVGrid(columns: [GridItem(.adaptive(minimum: sz(190)), spacing: sz(10), alignment: .top)], alignment: .leading, spacing: sz(10)) {
            ForEach(kpis, id: \.title) { k in
                VStack(alignment: .leading, spacing: sz(3)) {
                    Text(verbatim: k.title).font(Neon.font(12.5)).foregroundStyle(Neon.textSecondary)
                    Text(verbatim: k.value).font(Neon.font(22, weight: .semibold)).monospacedDigit().foregroundStyle(Neon.textPrimary)
                    if let d = k.detail {
                        Text(verbatim: d).font(Neon.font(11.5)).foregroundStyle(Neon.textSecondary).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(sz(10))
                .background(RoundedRectangle(cornerRadius: sz(8)).fill(Neon.stroke.opacity(0.35)))
                .accessibilityElement(children: .combine)
                .statsHint(k.title)
            }
        }
    }
}

struct AgentStatsBurnChart: View {
    let bars: [AgentStatsTable.BurnBar]

    /// #2348 G1: the colour of each key entry, in AgentStatsTable.burnSeries' order; Other is grey. Nine entries at
    /// most, so no colour repeats.
    static let palette: [Color] = [.blue, .green, .orange, .purple, .red, .cyan, .yellow, .pink]
    static func colours(_ ids: [String]) -> [Color] {
        ids.enumerated().map { i, p in p == AgentStatsTable.otherID ? .gray : palette[i % palette.count] }
    }

    /// #2367: what VoiceOver says for one bar: the part's shown title and its time, then its points. Never the id.
    static func spokenLabel(_ b: AgentStatsTable.BurnBar) -> String { OutsideText.shown(b.part, max: 60) + ", " + b.x }
    static func spokenValue(_ b: AgentStatsTable.BurnBar) -> String { AgentStatsTable.points(b.points) + " points" }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            if bars.isEmpty {
                AgentStatsNote("No points burned in this window").frame(height: sz(160))
            } else {
                // #2348 G1/G3/G4: Swift Charts' own legend sat inside the fixed frame: a hundred entries took the plot's
                // height (the y labels stacked) and spilled over the table. Its legend is off; the capped key is a row
                // of its own under the chart, so the plot keeps its height and nothing draws past the frame.
                let s = AgentStatsTable.burnSeries(bars), colours = Self.colours(s.ids)
                Chart(Array(s.bars.enumerated()), id: \.offset) { _, b in
                    BarMark(x: .value("Time", b.x), y: .value("Points", b.points))
                        .foregroundStyle(by: .value("Part", b.id))
                        // #2367: the series value is the row id ("s:<doc name>"); VoiceOver reads the title instead
                        .accessibilityLabel(Self.spokenLabel(b))
                        .accessibilityValue(Self.spokenValue(b))
                }
                .chartForegroundStyleScale(domain: s.ids, range: colours)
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
                        .font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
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
    /// from an older kit draws the table as before. #2349 R5: a column no row has a number in is left out (no column
    /// of dashes; hiddenNote says why once); with no rows at all every column stays, so the header still reads.
    static func columns(_ rows: [AgentStatsRow]) -> [AgentStatsColumn] {
        var out = numberColumns
        if rows.contains(where: { $0.qaReturn != nil }), let i = numberColumns.firstIndex(of: .capacityShare) { out.insert(.qaReturn, at: i + 1) }
        guard !rows.isEmpty else { return out }
        return out.filter { c in rows.contains { c.value($0) != nil } }
    }

    /// #2349 R5: the always-there columns these rows leave out (QA return is opt-in, never listed).
    static func hiddenColumns(_ rows: [AgentStatsRow]) -> [AgentStatsColumn] {
        let shown = columns(rows)
        return numberColumns.filter { !shown.contains($0) }
    }

    /// #2349 R5: one line under the table for the columns left out, each with its own reason. Closed hidden = no row has
    /// a closed value = nothing here is linked to a ledger project, so the ledger columns hidden with it say so. With
    /// Closed shown, Pts / entry (stats.py leaves it empty when nothing closed) says "no entry closed", and PRs merged
    /// and every other column say no row has a value. nil: none left out.
    static func hiddenNote(_ rows: [AgentStatsRow]) -> String? {
        let hidden = hiddenColumns(rows)
        let unlinked = hidden.contains(.closed)
        let linked = unlinked ? hidden.filter(AgentStatsColumn.ledgerColumns.contains) : []
        let noEntry = unlinked ? [] : hidden.filter { $0 == .perClosed }
        let other = hidden.filter { !linked.contains($0) && !noEntry.contains($0) }
        var parts: [String] = []
        if !linked.isEmpty { parts.append(linked.map(\.title).joined(separator: ", ") + " not shown: no session here is linked to a ledger project") }
        if !noEntry.isEmpty { parts.append(noEntry.map(\.title).joined(separator: ", ") + " not shown: no entry closed in this window") }
        if !other.isEmpty { parts.append(other.map(\.title).joined(separator: ", ") + " not shown: no row has a value in this window") }
        return parts.isEmpty ? nil : parts.joined(separator: ". ") + "."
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
        let cols = Self.columns(rows)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: sz(8)) {
                header(.name).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(cols, id: \.self) { header($0).frame(width: Self.cellWidth, alignment: .trailing) }
            }
            .padding(.vertical, sz(6)).padding(.horizontal, sz(8))
            Rectangle().fill(Neon.stroke).frame(height: 1)
            ForEach(rows) { r in row(r, parent: parent, cols: cols).id(r.id) }
            if let note = Self.hiddenNote(rows) { AgentStatsNote(note).padding(.top, sz(8)).padding(.horizontal, sz(8)) }
        }
    }

    static var cellWidth: CGFloat { sz(84) }

    func header(_ c: AgentStatsColumn) -> some View {
        Button { stats.sort.click(c) } label: {
            HStack(spacing: sz(3)) {
                Text(c.title)
                if stats.sort.column == c { Image(systemName: stats.sort.descending ? "chevron.down" : "chevron.up").font(Neon.font(8)) }
            }
            .font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textSecondary)
        }
        .buttonStyle(.plain)
        .statsHint(c.title)
    }

    func row(_ r: AgentStatsRow, parent: Double, cols: [AgentStatsColumn]) -> some View {
        let selected = stats.selection[stats.level] == r.id
        return HStack(spacing: sz(8)) {
            VStack(alignment: .leading, spacing: sz(3)) {
                HStack(spacing: sz(4)) {
                    Text(verbatim: OutsideText.shown(r.name, max: 80)).lineLimit(1)
                    if let n = r.note { Text(verbatim: n).foregroundStyle(Neon.textSecondary).font(Neon.font(12)) }
                }
                if !r.dimmed, parent > 0 { AgentStatsShareBar(share: (r.points ?? 0) / parent).statsHint(AgentStatsHints.shareBar) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // #2349 R5: only the shown columns (cols), each cell in its header's order
            ForEach(cols, id: \.self) { c in cellView(c, r) }
        }
        .font(Neon.font(13)).foregroundStyle(Neon.textPrimary)
        .opacity(r.dimmed ? 0.55 : 1)
        .padding(.vertical, sz(6)).padding(.horizontal, sz(8))
        .background(RoundedRectangle(cornerRadius: sz(5)).fill(selected ? Neon.blue.opacity(0.18) : .clear))
        .contentShape(Rectangle())
        .onTapGesture {
            stats.selection[stats.level] = r.id
            stats.drillSelected()
        }
    }

    /// A row's cell in column c: its text, with the spoken form where the cell abbreviates.
    @ViewBuilder func cellView(_ c: AgentStatsColumn, _ r: AgentStatsRow) -> some View {
        switch c {
        case .qaReturn: cell(Self.qaReturnText(r)).accessibilityLabel(Self.qaReturnLabel(r))
        case .compactions: cell(Self.compactionsText(r)).accessibilityLabel(Self.compactionsLabel(r) ?? "\u{2014}")
        default: cell(Self.cellText(c, r))
        }
    }

    /// The plain cells' text (QA return and Compactions have their own); nil draws a dash.
    static func cellText(_ c: AgentStatsColumn, _ r: AgentStatsRow) -> String? {
        switch c {
        case .name: r.name
        case .points: r.points.map(AgentStatsTable.points)
        case .spend: r.spend.map(AgentStatsTable.usd)
        case .closed: r.closed.map(String.init)
        case .prs: r.prs.map(String.init)
        case .perClosed: r.perClosed.map(AgentStatsTable.points)
        case .capacityShare: r.capacityShare.map(AgentStatsTable.percent)
        case .qaReturn: qaReturnText(r)
        case .compactions: compactionsText(r)
        case .rewrites: r.rewrites.map(AgentStatsTable.usd)
        }
    }

    func cell(_ s: String?) -> some View {
        Text(verbatim: s ?? "\u{2014}").monospacedDigit().frame(width: Self.cellWidth, alignment: .trailing)
    }
}

/// #2304: workers by tier: spend by model/effort and review pass/fail per reviewed tier as two bar charts, then each
/// tier's runs, spend and verdicts as read.
struct AgentStatsWorkers: View {
    let totals: AgentStatsDoc.Totals

    /// #2349 R2: the list's column headers (each has a hint).
    static let listHeaders = ["Tier", "Runs", "Spend", "Reviews"]

    /// #2349 n2: the hint key of a title here: Spend is this tier's worker spend, not the table's main-plus-workers one.
    static func hintKey(_ title: String) -> String { title == "Spend" ? "Worker spend" : title }

    var body: some View {
        if totals.workers.isEmpty {
            AgentStatsNote("No workers in this window")
        } else {
            HStack(alignment: .top, spacing: sz(18)) {
                chart("Spend", AgentStatsTable.tierSpend(totals), empty: "No worker spend")
                chart("Reviews", AgentStatsTable.tierReviews(totals), empty: "No reviews")
            }
            // #2349 R2: a table sized to its content: each tier's numbers sit right beside its name, right-aligned
            Grid(alignment: .leading, horizontalSpacing: sz(24), verticalSpacing: sz(6)) {
                GridRow {
                    ForEach(Self.listHeaders, id: \.self) { h in
                        Text(h).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textSecondary)
                            .gridColumnAlignment(h == "Tier" ? .leading : .trailing).statsHint(Self.hintKey(h))
                    }
                }
                ForEach(AgentStatsTable.workers(totals), id: \.tier) { w in
                    GridRow {
                        Text(verbatim: w.tier).lineLimit(1)
                        Text(verbatim: String(w.count)).monospacedDigit()
                        Text(w.usd.map(AgentStatsTable.usd) ?? "\u{2014}").monospacedDigit()
                        Text("\(w.reviews.pass) pass \u{00B7} \(w.reviews.fail) fail").monospacedDigit().foregroundStyle(Neon.textSecondary)
                    }
                }
            }
            .padding(.top, sz(6))
        }
    }

    @ViewBuilder func chart(_ title: String, _ bars: [AgentStatsTable.TierBar], empty: String) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text(title).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).statsHint(Self.hintKey(title))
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
        AgentStatsLines(lines: lines.map { ($0.title, $0.value) }, hints: true)
    }
}

/// #2304: each account's next weekly reset, beside the capacity the week-used number is measured against.
struct AgentStatsResets: View {
    let resets: [(label: String, at: String)]

    var body: some View {
        if resets.isEmpty { AgentStatsNote("No account readings in this window") }
        AgentStatsLines(lines: resets.map { ($0.label, $0.at) }, hints: false)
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

/// #2349 R1: one block of the page: a card with its header (the header's hint as tooltip and accessibility help) and
/// its content in 13 pt (scaled).
struct AgentStatsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: sz(10)) {
            Text(title).font(Neon.font(14, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .accessibilityAddTraits(.isHeader).statsHint(title)
            content.font(Neon.font(13)).foregroundStyle(Neon.textPrimary)
        }
        .padding(sz(14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .neonCard()
    }
}

struct AgentStatsNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(Neon.font(13)).foregroundStyle(Neon.textSecondary) }
}

/// #2349 R2: label/value pairs in a grid sized to the widest label, so each value sits beside its label instead of
/// at the far edge; `hints`: each label carries its AgentStatsHints sentence (the waste lines).
struct AgentStatsLines: View {
    let lines: [(title: String, value: String)]
    let hints: Bool

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: sz(20), verticalSpacing: sz(6)) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                GridRow {
                    Text(verbatim: l.title).foregroundStyle(Neon.textSecondary).statsHint(hints ? l.title : nil)
                    Text(verbatim: l.value).monospacedDigit()
                }
            }
        }
    }
}

extension View {
    /// #2349 R4: the metric's hint (AgentStatsHints) as the hover tooltip and the accessibility help; none: as is.
    @ViewBuilder func statsHint(_ title: String?) -> some View {
        if let h = title.flatMap(AgentStatsHints.of) { help(h).accessibilityHint(h) } else { self }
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
        .padding(sz(20))
        .frame(maxWidth: sz(AgentStatsView.contentMaxWidth))   // #2349 R1: the loaded page's column
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityLabel("Loading stats")
    }

    func block(height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: sz(6)).fill(Neon.stroke.opacity(0.35)).frame(height: height)
    }
}
