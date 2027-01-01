import Foundation

/// #3537: where a script of the Process Lab stands. `stopping` holds until the thread of the script has done its last thing.
enum ProcessLabScriptState: Equatable {
    case off, running, waiting, stopping
    case stopped, ended, programEnded
    case failed(ProcessLabScriptFault)

    /// A thread of this script is there.
    var isActive: Bool { self == .running || self == .waiting || self == .stopping }
}

/// What went wrong, for the person: the line of their text, when there is one, and a sentence.
/// The sentence can hold words of the script or of the program it reads, so a log or a crash report gets its size only.
struct ProcessLabScriptFault: Equatable {
    let line: Int?
    let sentence: String
}

extension ProcessLabScriptFault: CustomStringConvertible, CustomReflectable {
    var description: String { "fault of \(sentence.utf8.count) bytes" }
    var customMirror: Mirror { Mirror(self, children: ["sizes": description]) }
}

struct ProcessLabScriptLimits: Sendable {
    /// Longest text of a script, in bytes.
    var text = 1 << 20
    var memory = 32 << 20
    /// Of the text itself, from one wait to the next. The largest there is: Stop ends it, not a clock.
    var steps = Int32.max
    /// The `every` of a script that are there at once, with its text. They are counted outside of its memory.
    var tasks = 1_000
    /// Real time of one piece of an `every`.
    var round = Duration.seconds(1)
}

/// How many scripts run at once in all of Prosper.
@MainActor
final class ProcessLabScriptPlaces {
    static let shared = ProcessLabScriptPlaces()
    static let most = 8
    private(set) var taken = 0

    func take() -> Bool {
        guard taken < Self.most else { return false }
        taken += 1
        return true
    }

    func giveBack() { taken = max(0, taken - 1) }
}
