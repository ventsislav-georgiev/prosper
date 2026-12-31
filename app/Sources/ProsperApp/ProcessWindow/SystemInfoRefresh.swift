import AppKit
import StatsCore
import SwiftUI

// #3429: pause, refresh now and the interval of System Information, and the two tables of pages and disks.

/// Whether the window reads, and how often.
@MainActor
final class SystemRefresh: ObservableObject {
    /// Each second, as before there was a choice.
    nonisolated static let usual = ProcessInterval.one
    @Published var state: ProcessRefreshState
    init(_ interval: ProcessInterval) { state = ProcessRefreshState(interval: interval) }
}

/// At the right end of the title bar, so the pages lose no room. The words are those of the main window.
struct SystemRefreshBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var refreshing: SystemRefresh
    let model: SystemInfoModel

    static var pauseTip: (Bool) -> String {
        { $0 ? "Paused. Press to read this Mac again (\u{2318}P)" : "Pause: stop reading for this window (\u{2318}P)" }
    }
    static let refreshTip = "Read now (\u{2318}R)", intervalTip = "How often this Mac is read for this window"

    static let menuID = "system-refresh-interval"
    /// All that the menu draws, so that it stays open while the bar is drawn again; a new theme or size changes it.
    struct Entries: Equatable { let state: ProcessRefreshState, size: CGFloat, color: Color }

    var body: some View {
        let state = refreshing.state
        HStack(spacing: sz(4)) {
            button("Pause", "pause.fill", Self.pauseTip(state.isPaused), isOn: state.isPaused) { [weak model] in model?.togglePause() }
            button("Refresh", "arrow.clockwise", Self.refreshTip) { [weak model] in model?.refreshNow() }
            StableMenu(Self.menuID, entries: Entries(state: state, size: sz(11), color: Neon.textPrimary),
                       run: { [weak model] (one: ProcessInterval) in model?.choose(one) }) { entries, run in
                ForEach(ProcessInterval.allCases, id: \.self) { one in
                    Toggle("Every \(one.title)", isOn: Binding(get: { entries.state.interval == one }, set: { _ in run(one) }))
                }
            } label: { entries in
                Text(entries.state.text).font(.system(size: entries.size)).foregroundStyle(entries.color)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help(Self.intervalTip)
            .accessibilityLabel("Refresh Interval").accessibilityValue(state.spoken)
        }
        .padding(.trailing, sz(8))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private func button(_ name: String, _ symbol: String, _ tip: String, isOn: Bool = false, _ press: @escaping () -> Void) -> some View {
        Button(action: press) {
            Image(systemName: symbol).font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
                .frame(width: sz(22), height: sz(18))
                .background(RoundedRectangle(cornerRadius: sz(4)).fill(isOn ? Neon.cardHi : .clear))
                .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(isOn ? Neon.stroke : .clear, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tip)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// Wide enough for "Every 0.5 s" at every size of the text.
    static func accessory(_ model: SystemInfoModel) -> NSTitlebarAccessoryViewController {
        let bar = NSTitlebarAccessoryViewController()
        let host = NSHostingView(rootView: Themed(keepsViews: true) { SystemRefreshBar(refreshing: model.refreshing, model: model) })
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 165 * max(1, CGFloat(Preferences.uiScaleRange.upperBound)), height: 28)
        bar.layoutAttribute = .trailing
        bar.view = host
        return bar
    }
}

/// A small table: a name and numbers in each line. Beyond `most` lines it is scrolled.
struct SystemGrid: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)

    struct Head: Equatable { let name: String, tip: String, width: CGFloat }
    struct Line: Equatable, Identifiable {
        let id: String, name: String, cells: [String], tip: String
        /// In place of the cells.
        var note: String?
    }
    let title: String, first: String, heads: [Head], lines: [Line]
    /// Two, so that the graphs over it keep their height in the smallest window.
    static let most = 2

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(4)) {
                Text(first).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(heads, id: \.name) { head in Text(head.name).frame(width: sz(head.width), alignment: .trailing).help(head.tip) }
            }
            .lineLimit(1)
            .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            .padding(.horizontal, sz(6)).frame(height: SystemAdapterTable.line)
            .padding(.trailing, SystemAdapterTable.bar(lines.count, most: Self.most))
            .accessibilityHidden(true)          // each line says it
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if lines.count > Self.most {
                ScrollView(.vertical) { rows }.scrollBounceBehavior(.basedOnSize).frame(height: SystemAdapterTable.line * CGFloat(Self.most))
            } else {
                rows
            }
        }
        .background(Neon.card)
        .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(lines) { line in
                HStack(spacing: sz(4)) {
                    Text(line.name).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    if let note = line.note {
                        Text(note).foregroundStyle(Neon.textSecondary).fixedSize()
                    } else {
                        ForEach(Array(zip(heads, line.cells)), id: \.0.name) { head, cell in Text(cell).frame(width: sz(head.width), alignment: .trailing) }
                    }
                }
                .lineLimit(1)
                .font(Font(SystemAdapterTable.font)).foregroundStyle(Neon.textPrimary)
                .padding(.horizontal, sz(6)).frame(height: SystemAdapterTable.line)
                .contentShape(Rectangle())
                .help(line.tip)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.name)
                .accessibilityValue(spoken(line))
            }
        }
    }
    func spoken(_ line: Line) -> String { line.note ?? zip(heads, line.cells).map { "\($0.name) \($1)" }.joined(separator: ", ") }

    // MARK: the pages of memory

    /// "0.4", "12", "1,234"; from a billion on in millions.
    static func count(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0, value < 1e18 else { return ProcessCellContent.dash }
        if value >= 1e9 { return "\(Int((value / 1e6).rounded()).formatted()) M" }
        if value > 0, value < 9.95 { return value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", max(0.1, value)) }
        return Int(value.rounded()).formatted()
    }

    static func paging(_ now: MacPaging?) -> SystemGrid {
        let page = "Pages are pieces of \(getpagesize() / 1_024) KB."
        let rate = now?.rate, all = now?.total
        return SystemGrid(title: "Pages", first: "Pages", heads: [
            Head(name: "Page-ins", tip: "Read from the disk: parts of programs and of files. \(page)", width: 76),
            Head(name: "Page-outs", tip: "Parts of files written back to the disk. \(page)", width: 76),
            Head(name: "Swap-ins", tip: "Memory brought back from the disk. \(page)", width: 76),
            Head(name: "Swap-outs", tip: "Memory moved to the disk to make room. \(page)", width: 76),
        ], lines: [
            Line(id: "rate", name: "Per second", cells: [rate?.pageIns, rate?.pageOuts, rate?.swapIns, rate?.swapOuts].map(count),
                 tip: "On average since the reading before"),
            Line(id: "all", name: "Since the start", cells: [all?.pageIns, all?.pageOuts, all?.swapIns, all?.swapOuts].map { count($0.map { Double($0) }) },
                 tip: "Since this Mac was started"),
        ])
    }

    // MARK: the times of the disks

    static let untold = "It does not tell its times"
    static func milliseconds(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return ProcessCellContent.dash }
        return String(format: value < 10 ? "%.2f ms" : "%.0f ms", value)
    }
    static func disks(_ disks: [DiskTimes]) -> SystemGrid {
        SystemGrid(title: "Disks", first: "Disk", heads: [
            Head(name: "Active time", tip: "How much of the time the disk was busy, at the most: operations at the same moment are added up, but never to more than 100%",
                 width: 72),
            Head(name: "Read response", tip: "How long one read took, on average since the reading before. A dash: nothing was read", width: 92),
            Head(name: "Write response", tip: "How long one write took, on average since the reading before. A dash: nothing was written", width: 92),
        ], lines: disks.map { disk in
            Line(id: "\(disk.id)", name: disk.name, cells: [SystemText.text(disk.active, .percent), milliseconds(disk.readResponse), milliseconds(disk.writeResponse)],
                 tip: disk.name, note: disk.isTold ? nil : untold)
        })
    }
}
