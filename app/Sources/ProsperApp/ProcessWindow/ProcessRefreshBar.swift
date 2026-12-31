import Foundation

/// #3025: how long the Process Inspector waits between two readings, in milliseconds as they are stored.
enum ProcessInterval: Int, CaseIterable, Sendable {
    case half = 500, one = 1_000, two = 2_000, five = 5_000, ten = 10_000

    static let usual = two

    /// A value that is none of these, or no number at all, is the usual one.
    init(stored: Any?, usual: ProcessInterval = .usual) { self = (stored as? Int).flatMap(Self.init(rawValue:)) ?? usual }

    /// #3429
    var seconds: Double { Double(rawValue) / 1_000 }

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
    /// In the status bar, where there is little room.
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

/// #3025: what the status bar and the View menu say about the readings.
struct ProcessRefreshState: Equatable {
    var interval = ProcessInterval.usual
    var isPaused = false

    var text: String { isPaused ? "Paused" : interval.short }
    var spoken: String { isPaused ? "Paused" : "Every \(interval.title)" }
}
