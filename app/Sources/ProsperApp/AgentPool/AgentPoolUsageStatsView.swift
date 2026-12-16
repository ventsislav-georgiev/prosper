import Charts
import ProsperEngineKernel
import ProsperAgentPool
import Foundation
import SwiftUI

/// #2644: the card's model (AgentPoolUsageStatsModel) is in ProsperAgentPool (AgentPoolUsageStatsModel.swift); this file draws it.

struct AgentPoolUsageStatsSection: View {
    @ObservedObject var model: AgentPoolUsageStatsModel

    static let footer = "Read from this Mac's usage record when the pane opens, when the range changes and on Refresh. "
        + "Session ids are cut to their first characters. Quota checks count for utilisation only."

    var body: some View {
        content.onAppear { model.appeared() }
    }

    /// The card without its appear hook (the tests read its strings from here).
    var content: some View {
        NeonSection("Usage history", footer: Self.footer) {
            VStack(alignment: .leading, spacing: sz(12)) {
                fitting {
                    Picker("Range", selection: Binding(get: { model.span }, set: { model.select($0) })) {
                        ForEach(AgentPoolUsageStatsModel.Span.allCases) { Text($0.rawValue).tag($0) }
                    }
                    // #2219: the Picker's title is the one name VoiceOver reads (a second accessibilityLabel read it twice).
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Button(model.loading ? "Reading\u{2026}" : "Refresh") { model.reload() }
                        .buttonStyle(.neon).fixedSize().disabled(model.loading)
                }
                if let s = model.shown {
                    shownView(s)
                } else {
                    caption("Not read yet.")
                }
            }
        }
    }

    @ViewBuilder
    private func shownView(_ s: AgentPoolUsageStatsModel.Shown) -> some View {
        if s.skipped > 0 {
            caption("\(AgentPoolUsageStatsModel.Shown.count(s.skipped, "unreadable row")) skipped.", color: Neon.magenta)
        }
        if s.truncated {
            caption("Only the first \(AgentPoolUsageReader.rowsMax.formatted()) rows of this range were read; later ones are not drawn.", color: Neon.magenta)
        }
        if s.filesNotRead > 0 {
            caption("\(AgentPoolUsageStatsModel.Shown.count(s.filesNotRead, "usage file")) could not be read.", color: Neon.magenta)
        }
        if s.rows == 0 {
            caption("No usage recorded in this range.")
        } else {
            let charts = s.charts(model.grouping)
            ForEach(Array(charts.enumerated()), id: \.offset) { i, c in
                VStack(alignment: .leading, spacing: sz(6)) {
                    Text(c.title).font(Neon.font(.caption)).foregroundStyle(Neon.textPrimary)
                    // The picker sits above the chart: the chart is one ignored element, which would hide it from VoiceOver.
                    if i == 1 {
                        Picker("Group by", selection: $model.grouping) {
                            ForEach(AgentPoolUsageStatsModel.Grouping.allCases.filter { $0 != .harness || s.hasHarnessSplit }) { Text($0.rawValue).tag($0) }
                        }
                        // #2219: the title is the one name (as Range above).
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    // An element with no role (AXUnknown, a plain shape's too) is served with its label but no AXValue; as an
                    // image it keeps both (testAnElementOnAChartKeepsItsValueProbe).
                    chart(i, s)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(c.title)
                        .accessibilityValue(c.summary)
                        .accessibilityAddTraits(.isImage)
                    // Outside the chart's ignored element: the legend is drawn here (wrapping), not by Swift Charts.
                    if let key = Self.legendKey(i, s) { AgentPoolChartLegend(key: key) }
                }
            }
        }
    }

    /// The names and colours of chart `i`'s series: the chart's scale and its legend both read this.
    static func legendKey(_ i: Int, _ s: AgentPoolUsageStatsModel.Shown) -> AgentPoolLegendKey? {
        switch i {
        case 0: return AgentPoolLegendKey(s.utilization.filter { !$0.points.isEmpty }.map(\.name))
        case 1: return AgentPoolLegendKey(AgentPoolUsageStatsModel.kinds)
        case 2: return AgentPoolLegendKey(s.cache.filter { !$0.points.isEmpty }.map(\.name))
        default: return AgentPoolLegendKey(s.finish.flatMap { ["\($0.model) median", "\($0.model) 90th"] })
        }
    }

    @ViewBuilder
    private func chart(_ i: Int, _ s: AgentPoolUsageStatsModel.Shown) -> some View {
        switch i {
        case 0: lines(s.utilization, y: "Percent", key: Self.legendKey(i, s)).frame(height: sz(160))
        case 1: bars(s.tokens[model.grouping] ?? [], key: Self.legendKey(i, s)).frame(height: sz(160))
        case 2: lines(s.cache, y: "Percent", key: Self.legendKey(i, s)).chartYScale(domain: 0...100).frame(height: sz(160))
        default: finish(s.finish, key: Self.legendKey(i, s)).frame(height: sz(160))
        }
    }

    private func lines(_ lines: [AgentPoolUsageStatsModel.Line], y: String, key: AgentPoolLegendKey?) -> some View {
        Chart {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                ForEach(Array(l.points.enumerated()), id: \.offset) { _, p in
                    LineMark(x: .value("Time", Date(timeIntervalSince1970: p.t)), y: .value(y, p.value), series: .value("Line", l.name))
                        .foregroundStyle(by: .value("Line", l.name))
                }
                ForEach(Array(l.markers.enumerated()), id: \.offset) { _, t in
                    RuleMark(x: .value("Marker", Date(timeIntervalSince1970: t)))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .foregroundStyle(Neon.textSecondary)
                }
            }
        }
        .legendScale(key)
    }

    private func bars(_ bars: [AgentPoolUsageStatsModel.Bar], key: AgentPoolLegendKey?) -> some View {
        Chart {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, b in
                ForEach(Array(zip(AgentPoolUsageStatsModel.kinds, b.kinds).enumerated()), id: \.offset) { _, k in
                    BarMark(x: .value("Group", b.name), y: .value("Tokens", k.1))
                        .foregroundStyle(by: .value("Kind", k.0))
                }
            }
        }
        .chartYAxis {
            AxisMarks { v in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let d = v.as(Int.self).map(Double.init) ?? v.as(Double.self) { Text(Self.axisTokens(d)) }
                }
            }
        }
        .legendScale(key)
    }

    /// Compact English token count for the axis, the same in every locale (built by hand, no Locale).
    static func axisTokens(_ v: Double) -> String {
        guard v.isFinite, v >= 1 else { return "0" }
        let (div, unit): (Double, String) = v >= 1e9 ? (1e9, "B") : v >= 1e6 ? (1e6, "M") : v >= 1e3 ? (1e3, "K") : (1, "")
        let r = (v / div * 10).rounded() / 10
        return (r == r.rounded() ? String(Int(r)) : String(r)) + unit
    }

    private func finish(_ rows: [AgentPoolUsageStatsModel.Finish], key: AgentPoolLegendKey?) -> some View {
        Chart {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, f in
                LineMark(x: .value("Day", f.day), y: .value("Seconds", f.median / 1000), series: .value("Series", "\(f.model) median"))
                    .foregroundStyle(by: .value("Series", "\(f.model) median")).symbol(.circle)
                LineMark(x: .value("Day", f.day), y: .value("Seconds", f.p90 / 1000), series: .value("Series", "\(f.model) 90th"))
                    .foregroundStyle(by: .value("Series", "\(f.model) 90th")).symbol(.circle)
            }
        }
        .legendScale(key)
    }

    private func caption(_ text: String, color: Color = Neon.textSecondary) -> some View {
        Text(text).font(Neon.font(.caption)).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// One row when it fits, stacked when it does not (as AgentPoolPane.fitting).
    private func fitting<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        let c = content()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: sz(8)) { c }
            VStack(alignment: .leading, spacing: sz(6)) { c }
        }
    }
}

/// A chart's series names and their colours, in the order of the marks' first appearance (what Swift Charts' own scale
/// would use).
/// shortcut: the palette repeats after 10 names (utilisation can reach seriesMax 24), so a colour then repeats; upgrade with a longer palette.
struct AgentPoolLegendKey: Equatable {
    static let palette: [Color] = [.blue, .green, .orange, .purple, .red, .cyan, .yellow, .pink, .teal, .indigo]
    let names: [String]
    var colours: [Color] { names.indices.map { Self.palette[$0 % Self.palette.count] } }

    init(_ names: [String]) {
        var seen = Set<String>()
        self.names = names.filter { seen.insert($0).inserted }
    }
}

private extension View {
    /// Swift Charts' own legend off; the colours fixed to the key's, which the card's legend draws too.
    func legendScale(_ key: AgentPoolLegendKey?) -> some View {
        chartLegend(.hidden).chartForegroundStyleScale(domain: key?.names ?? [], range: key?.colours ?? [])
    }
}

/// The legend under a chart: swatch and name, wrapping onto more lines at the card width.
struct AgentPoolChartLegend: View {
    let key: AgentPoolLegendKey

    var body: some View {
        AgentPoolWrapLayout(spacing: sz(12), lineSpacing: sz(4)) {
            ForEach(Array(zip(key.names, key.colours).enumerated()), id: \.offset) { _, nc in
                HStack(spacing: sz(4)) {
                    Circle().fill(nc.1).frame(width: sz(8), height: sz(8))
                    Text(nc.0).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(nc.0)
            }
        }
    }
}

/// Left to right; an item that would pass the proposed width starts a new line; an item wider than the width is proposed
/// the width itself (its text truncates), so nothing is placed past it.
struct AgentPoolWrapLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    private func place(_ subviews: Subviews, _ width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + s.width > width { y += lineH + lineSpacing; x = 0; lineH = 0 }
            frames.append(CGRect(x: x, y: y, width: s.width, height: s.height))
            x += s.width + spacing
            lineH = max(lineH, s.height)
            widest = max(widest, x - spacing)
        }
        return (frames, CGSize(width: widest, height: frames.isEmpty ? 0 : y + lineH))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let f = place(subviews, bounds.width).frames
        for (v, r) in zip(subviews, f) {
            v.place(at: CGPoint(x: bounds.minX + r.minX, y: bounds.minY + r.minY), proposal: ProposedViewSize(width: r.width, height: r.height))
        }
    }
}
