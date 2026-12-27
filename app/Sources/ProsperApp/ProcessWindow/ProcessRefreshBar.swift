import SwiftUI

/// #3025: how long the Process Inspector waits between two readings, in milliseconds as they are stored.
enum ProcessInterval: Int, CaseIterable, Sendable {
    case half = 500, one = 1_000, two = 2_000, five = 5_000, ten = 10_000

    static let usual = two

    /// A value that is none of these, or no number at all, is the usual one.
    init(stored: Any?) { self = (stored as? Int).flatMap(Self.init(rawValue:)) ?? .usual }

    var time: Duration { .milliseconds(rawValue) }
    var title: String {
        switch self {
        case .half: "0.5 seconds"
        case .one: "1 second"
        case .two: "2 seconds"
        case .five: "5 seconds"
        case .ten: "10 seconds"
        }
    }
    /// In the bar, where there is little room.
    var short: String {
        switch self {
        case .half: "Every 0.5 s"
        case .one: "Every 1 s"
        case .two: "Every 2 s"
        case .five: "Every 5 s"
        case .ten: "Every 10 s"
        }
    }
}

/// #3025: what the bar says about the readings, and what its menu draws.
struct ProcessRefreshState: Equatable {
    var interval = ProcessInterval.usual
    var isPaused = false

    var text: String { isPaused ? "Paused" : interval.short }
    var spoken: String { isPaused ? "Paused" : "Every \(interval.title)" }
}

/// #3025: at the left of the bar under the table: the interval or "Paused", its menu, and Pause. It draws again when
/// one of them changes, not at each refresh.
struct ProcessRefreshControls: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel
    static let menuID = "process.refresh"
    enum Verb { case refresh, choose(ProcessInterval) }

    var body: some View {
        HStack(spacing: sz(8)) {
            StableMenu(Self.menuID, entries: model.refresh, run: { run($0) }) { state, run in
                Button("Refresh Now") { run(.refresh) }
                Divider()
                ForEach(ProcessInterval.allCases, id: \.self) { interval in
                    Toggle("Every \(interval.title)", isOn: Binding(get: { state.interval == interval }, set: { _ in run(.choose(interval)) }))
                }
            } label: { state in
                Text(state.text).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("How often the list is read. Refresh Now: \u{2318}R")
            .accessibilityLabel("Refresh")
            .accessibilityValue(model.refresh.spoken)
            ProcessButton(title: model.refresh.isPaused ? "Resume" : "Pause") { model.togglePause() }
                .help(model.refresh.isPaused ? "Read the list again (\u{2318}P in the table)" : "Stop reading the list (\u{2318}P in the table)")
        }
    }

    private func run(_ verb: Verb) {
        switch verb {
        case .refresh: model.refreshNow()
        case .choose(let interval): model.choose(interval)
        }
    }
}
