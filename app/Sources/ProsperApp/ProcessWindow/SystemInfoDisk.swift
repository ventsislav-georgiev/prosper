import StatsCore
import SwiftUI

// #3147: the health of the disk on the page Disk. It only looks: nothing is written to a disk or to its controller.

/// One answer of the start disk. `smart` nil: it tells nothing about its health.
struct SystemHealth: Equatable, Sendable {
    var smart: DiskSMART?
}

enum SystemHealthText {
    static let title = "Disk health"
    static let none = "This disk tells nothing about its health"
    static let calm = "No warning"
    static let advice = "Make sure you have a backup"
    static let told = "as the disk itself tells it"
    static let titleTip = "Of the disk this Mac started from, \(told). Read when this page is opened, then once a minute"

    private static let words: [(DiskSMART.Warning, String)] = [
        (.spare, "spare below its limit"), (.temperature, "temperature out of range"), (.reliability, "less reliable"),
        (.readOnly, "can only be read"), (.backup, "backup of memory failed"),
    ]

    /// What the disk warns of, in words; nil: of nothing.
    static func warning(_ smart: DiskSMART) -> String? {
        guard !smart.warning.isEmpty else { return nil }
        var said = words.filter { smart.warning.contains($0.0) }.map(\.1)
        if !smart.warning.isSubset(of: DiskSMART.Warning(words.map(\.0))) { said.append("of a kind not known") }
        return "Warning: \(said.joined(separator: ", ")). \(advice)."
    }

    /// A count that is more than its room is no number.
    static func bytes(_ count: UInt64) -> String { count == .max ? ProcessCellContent.dash : StatsFormat.bytes(Double(count)) }
}

extension SystemFigures {
    /// nil: not read yet. Written as in System Stats.
    static func health(_ smart: DiskSMART?) -> [Row] {
        func row(_ name: String, _ tip: String, _ value: (DiskSMART) -> String?) -> Row {
            Row(name: name, value: smart.flatMap(value) ?? ProcessCellContent.dash, tip: "\(tip), \(SystemHealthText.told)")
        }
        let used = smart.map { ". \($0.percentUsed)% of its life is used" } ?? "", limit = smart.map { ". Its limit is \($0.spareLimit)%" } ?? ""
        return [
            row("Health", "What is left of the life it was made for\(used)") { "\($0.healthPercent)%" },
            row("Spare", "What is left of the room kept for worn parts\(limit)") { "\($0.spare)%" },
            row("Temperature", "The temperature of the disk") { $0.celsius.map(StatsFormat.tempDetail) },
            row("Written in its life", "All that was ever written to it") { SystemHealthText.bytes($0.totalWritten) },
            row("Read in its life", "All that was ever read from it") { SystemHealthText.bytes($0.totalRead) },
            row("Hours on", "How long it has been switched on, all together") { "\($0.powerOnHours) h" },
            row("Times switched on", "How often it was switched on") { "\($0.powerCycles)" },
            row("Not shut down properly", "How often its power went away without a word before") { "\($0.unsafeShutdowns)" },
            row("Errors", "How often what is stored on it could not be read or was not right") { "\($0.mediaErrors)" },
        ]
    }
}

/// The disk's warning, in the theme's colour for one and in words.
struct SystemHealthWarning: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(4)) {
            Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(Neon.font(11)).foregroundStyle(Color(nsColor: ProcessStatisticsLook.readable(Neon.magenta)))
        .contentShape(Rectangle())
        .help("The disk's own warning, \(SystemHealthText.told)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// As wide as the two boxes over it, with the looks of `SystemFigureBoxes`.
struct SystemHealthBox: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    /// nil: not read yet.
    let health: SystemHealth?

    static let gap: CGFloat = 18
    static var width: CGFloat { 2 * SystemFigureBoxes.width + sz(6) }
    static var columnWidth: CGFloat { (width - 2 * sz(6) - sz(gap)) / 2 }
    /// The rows of each of the two columns.
    static func columns(_ smart: DiskSMART?) -> [[SystemFigures.Row]] {
        let rows = SystemFigures.health(smart)
        return [Array(rows.prefix(5)), Array(rows.dropFirst(5))]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            Text(SystemHealthText.title).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary).fixedSize().help(SystemHealthText.titleTip)
            if let health, health.smart == nil {
                Text(SystemHealthText.none).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
                    .help("Some external disks and virtual Macs say nothing")
            } else {
                if let text = health?.smart.flatMap(SystemHealthText.warning) {
                    SystemHealthWarning(text: text)
                } else {
                    Text(health == nil ? ProcessCellContent.dash : SystemHealthText.calm).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
                        .help("The disk warns of nothing, \(SystemHealthText.told)")
                }
                HStack(alignment: .top, spacing: sz(Self.gap)) {
                    ForEach(Array(Self.columns(health?.smart).enumerated()), id: \.offset) { _, rows in
                        VStack(alignment: .leading, spacing: sz(2)) { ForEach(rows) { SystemFigureLine(row: $0) } }.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
        .frame(maxWidth: Self.width, alignment: .topLeading)
        .background(Neon.card)
        .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(SystemHealthText.title)
    }
}
