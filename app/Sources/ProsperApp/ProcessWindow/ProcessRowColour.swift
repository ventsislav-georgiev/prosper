import AppKit
import ProsperEngineKernel
import StatsCore

/// #3091: what the colour of a row says. The first one that is true and switched on wins, in this order.
enum ProcessRowKind: String, CaseIterable, Sendable {
    case new, ended, debugged, suspended, background, root, system, job, own
    /// #3369: an app that takes no events. It stands behind what explains it: a debugger, or that it was stopped.
    case notResponding
    /// #3131: of a library, never of a program: no switch and no place in the legend.
    case unsigned
    /// #3140: of a region of memory, as `unsigned`; also in this order.
    case executable, changed, privatePages
    /// #3361: of a thread.
    case running, waiting
    /// #3095: the person gave it to the program. No switch; one line in the legend for all.
    case highlightRed, highlightOrange, highlightYellow, highlightGreen, highlightBlue, highlightPurple
    static let allCases: [ProcessRowKind] = [.new, .ended, .debugged, .suspended, .notResponding, .background, .root, .system, .job, .own]
    static let ofPages: [ProcessRowKind] = [.unsigned, .executable, .changed, .privatePages, .running, .waiting]
    static let highlights = ProcessHighlight.allCases.map(\.kind)
    static let highlighted = "Highlighted by you"

    var name: String {
        switch self {
        case .new: "New"
        case .ended: "Ended"
        case .debugged: "Debugged"
        case .suspended: "Suspended"
        case .notResponding: "Not responding"
        case .background: "Background"
        case .root: "Root"
        case .system: "macOS"
        case .job: "Launchd job"
        case .own: "Mine"
        case .unsigned: "Unsigned"
        case .executable: "Executable"
        case .changed: "Changed"
        case .privatePages: "Private"
        case .running: "Running"
        case .waiting: "Waiting"
        case .highlightRed: "Red"
        case .highlightOrange: "Orange"
        case .highlightYellow: "Yellow"
        case .highlightGreen: "Green"
        case .highlightBlue: "Blue"
        case .highlightPurple: "Purple"
        }
    }

    var meaning: String {
        switch self {
        case .new: "Has just started; shown for a moment"
        case .ended: "Has just ended; shown for a moment"
        case .debugged: "A debugger is attached to it"
        case .suspended: "Stopped; it does not run until it is resumed"
        case .notResponding: "Takes no clicks or keys now: busy, or it hangs"
        case .background: "macOS runs it in the background, with low priority"
        case .root: "Runs as root and is not part of macOS"
        case .system: "Part of macOS, whoever runs it"
        case .job: "Started by launchd and not an app you opened"
        case .own: "Runs as you"
        case .unsigned: "Has no valid signature"
        case .executable: "The program can run code from it"
        case .changed: "The program has changed its own copy of it"
        case .privatePages: "Has pages in memory that no other program uses"
        case .running: "Runs on a core, or is ready to"
        case .waiting: "Waits for work, an answer or a time"
        case .highlightRed, .highlightOrange, .highlightYellow, .highlightGreen, .highlightBlue, .highlightPurple: Self.highlighted
        }
    }

    /// In what VoiceOver says for a row.
    var word: String {
        switch self {
        case .system: "part of macOS"
        case .job: "launchd job"
        case .own: "yours"
        case .notResponding: "not responding"
        case .unsigned: "no valid signature"
        case .privatePages: "private"
        case .highlightRed, .highlightOrange, .highlightYellow, .highlightGreen, .highlightBlue, .highlightPurple: "highlighted \(name.lowercased())"
        default: rawValue
        }
    }

    /// The light theme's fill, 0xRRGGBB. #3158: the more rows a kind has, the quieter it is: macOS is nearly plain. Kinds that
    /// red and green alone would tell apart differ in brightness too, for people who do not see that difference.
    var rgb: Int {
        switch self {
        case .new: 0xAADF91
        case .ended: 0xE87474
        case .debugged: 0xB9ABF5
        case .suspended: 0x9E9E9E
        case .notResponding: 0xF060D0
        case .background: 0x7AE0B5
        case .root: 0xF5AC64
        case .system: 0xE1EAF5
        case .job: 0x98C9DB
        case .own: 0xFFFFCE
        case .unsigned: 0xFFC4C4
        case .executable: 0xF587C2
        case .changed: 0x5CC6EB
        case .privatePages: 0xFFF0E0
        case .running: 0xC6FF8C
        case .waiting: 0xB8BFE6
        case .highlightRed: 0xF19899
        case .highlightOrange: 0xFE7E41
        case .highlightYellow: 0xDFD463
        case .highlightGreen: 0x7CB78E
        case .highlightBlue: 0x5F98E8
        case .highlightPurple: 0xC478E6
        }
    }

    /// The dark theme's: how strong the same hue is, and how much of the brightness that the text allows it has. The kinds
    /// that most rows have are the calm ones.
    fileprivate var dark: (saturation: Double, share: Double) {
        switch self {
        case .new: (0.62, 0.6)
        case .ended: (0.58, 0.4)
        case .debugged: (0.43, 0.58)
        case .suspended: (0, 0.62)
        case .notResponding: (0.95, 0.9)
        case .background: (0.8, 0.48)
        case .root: (0.82, 0.45)
        case .system: (0.36, 0.15)
        case .job: (0.6, 0.38)
        case .own: (0.5, 0.2)
        case .unsigned: (0.32, 0.85)
        case .executable: (0.65, 0.5)
        case .changed: (0.78, 0.85)
        case .privatePages: (0.35, 0.95)
        case .running: (0.8, 0.95)
        case .waiting: (0.55, 0.2)
        case .highlightRed: (0.74, 0.46)
        case .highlightOrange: (0.82, 0.72)
        case .highlightYellow: (0.76, 0.76)
        case .highlightGreen: (0.88, 0.72)
        case .highlightBlue: (0.78, 0.64)
        case .highlightPurple: (0.64, 0.42)
        }
    }

    static func first(_ traits: ProcessRowTraits, off: Set<ProcessRowKind>) -> ProcessRowKind? {
        allCases.first { traits.contains(ProcessRowTraits($0)) && !off.contains($0) }
    }

    /// As it was stored: the ones that are switched off. What has another shape, or a name of a newer version, is passed over.
    static func off(stored: Any?) -> Set<ProcessRowKind> {
        Set((stored as? [Any] ?? []).compactMap { ($0 as? String).flatMap(ProcessRowKind.init(rawValue:)) })
    }
    /// #3543: likewise the ones in bold; only kinds that the list of colours has, so that each can be taken back there.
    static func bold(stored: Any?) -> Set<ProcessRowKind> { off(stored: stored).intersection(allCases) }
}

/// #3543: how long the rows of new and ended programs, files and the like keep their colour, in every list. A round that has begun
/// keeps the time it began with.
@MainActor
enum ProcessMarkTime {
    nonisolated static let usual = 1, choices = [1, 2, 5, 10]
    /// Set by `ProcessFrame`, which keeps the choice.
    private(set) static var seconds = usual
    static var now: Duration { .seconds(seconds) }

    static func set(_ new: Int) { seconds = known(new) }
    nonisolated static func known(_ stored: Any?) -> Int { (stored as? Int).flatMap { choices.contains($0) ? $0 : nil } ?? usual }
    nonisolated static func title(_ seconds: Int) -> String { seconds == 1 ? "1 Second" : "\(seconds) Seconds" }
}

/// All that is true of a process, for the switches: with a colour off the next one that is true counts.
struct ProcessRowTraits: OptionSet, Sendable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }
    init(_ kind: ProcessRowKind) { rawValue = 1 << (ProcessRowKind.allCases.firstIndex(of: kind) ?? 0) }

    private static let debugged = Self(.debugged), suspended = Self(.suspended), background = Self(.background), notResponding = Self(.notResponding)
    private static let root = Self(.root), system = Self(.system), job = Self(.job), own = Self(.own)

    /// From the reading alone. A fact that is not known makes nothing true.
    init(_ row: ProcessRow, ownUser: uid_t = ProcessCellContent.ownUser) {
        var all: Self = []
        if row.isTraced { all.insert(.debugged) }
        if row.state == .stopped { all.insert(.suspended) }
        if row.isNotResponding { all.insert(.notResponding) }
        if row.isBackground == true { all.insert(.background) }
        if Self.isOfMacOS(row) {
            all.insert(.system)
        } else if row.path != nil, row.userID == 0 {
            all.insert(.root)
        }
        if row.id.pid != 0, let path = row.path {
            if row.parentPID == 1, !Self.isApp(path) { all.insert(.job) }
        }
        if row.userID == ownUser { all.insert(.own) }
        self = all
    }

    static func of(_ rows: [ProcessRow]) -> [ProcessIdentity: ProcessRowTraits] {
        Dictionary(rows.lazy.map { ($0.id, ProcessRowTraits($0)) }, uniquingKeysWith: { a, _ in a })
    }

    /// #3124: also what "Hide Apple's System Processes" goes by. The kernel has no file; another one without a path is not known.
    static func isOfMacOS(_ row: ProcessRow) -> Bool { row.id.pid == 0 || row.path.map(isOfMacOS) ?? false }

    /// The places only macOS itself writes to. /usr/local and the data volume are the person's.
    static func isOfMacOS(_ path: String) -> Bool {
        if path.hasPrefix("/System/") { return !path.hasPrefix("/System/Volumes/Data/") }
        if path.hasPrefix("/usr/") { return !path.hasPrefix("/usr/local/") }
        return path.hasPrefix("/sbin/") || path.hasPrefix("/bin/") || path.hasPrefix("/Library/Apple/")
    }

    /// The main program of an app that stands in no other app: launchd starts those too, when the person opens them.
    static func isApp(_ path: String) -> Bool {
        guard let app = path.range(of: ".app/") else { return false }
        var rest = path[app.upperBound...]
        // An iPad or iPhone app has its program right in its folder, and from the App Store that folder in a "Wrapper".
        if rest.hasPrefix("Wrapper/"), let inner = rest.range(of: ".app/") { rest = rest[inner.upperBound...] }
        if rest.hasPrefix("Contents/MacOS/") { rest = rest.dropFirst("Contents/MacOS/".count) }
        return !rest.isEmpty && !rest.contains("/")
    }
}

/// #3091: the rows that have just come and the ones that have just ended. A round is one reading; its marks end together.
struct ProcessRowMarks: Equatable, Sendable {
    struct Ended: Equatable, Sendable {
        var row: ProcessRow, round: Int         // with its last values
    }
    private(set) var new: [ProcessIdentity: Int] = [:]
    private(set) var ended: [ProcessIdentity: Ended] = [:]

    var isEmpty: Bool { new.isEmpty && ended.isEmpty }
    var endedRows: [ProcessRow] { ended.values.map(\.row) }
    var oldest: Int? { (Array(new.values) + ended.values.map(\.round)).min() }
    func has(round: Int) -> Bool { new.values.contains(round) || ended.values.contains { $0.round == round } }

    mutating func take(_ rows: [ProcessRow], after last: [ProcessRow], round: Int, off: Set<ProcessRowKind>) {
        let there = Set(rows.lazy.map(\.id)), before = Set(last.lazy.map(\.id))
        if !off.contains(.new) {
            // One that the kernel left out of a single list is not new.
            for id in there where !before.contains(id) && ended[id] == nil { new[id] = round }
        }
        new = new.filter { there.contains($0.key) }
        ended = ended.filter { !there.contains($0.key) }
        guard !off.contains(.ended) else { return }
        for row in last where !there.contains(row.id) { ended[row.id] = Ended(row: row, round: round) }
    }

    mutating func expire(through round: Int) {
        new = new.filter { $0.value > round }
        ended = ended.filter { $0.value.round > round }
    }

    /// #3233: what a column showed goes with it, here too. What an ended program had stays while its column does.
    mutating func forget(arguments: Bool, folders: Bool) {
        for id in ended.keys where arguments && ended[id]?.row.commandLine != nil { ended[id]?.row.commandLine = nil }
        for id in ended.keys where folders && ended[id]?.row.workingFolder != nil { ended[id]?.row.workingFolder = nil }
    }

    mutating func drop(_ off: Set<ProcessRowKind>) {
        if off.contains(.new) { new = [:] }
        if off.contains(.ended) { ended = [:] }
    }
}

/// What a reading needs of the one before it. Without a gap (the first one, a pause, a covered window) it marks what changed.
struct ProcessRowPast: Sendable {
    var last: [ProcessRow] = []
    var marks = ProcessRowMarks()
    var isGap = true
    var round = 0
    var off: Set<ProcessRowKind> = []
    /// #3381: somebody sees the list itself: only then a signature is asked for again.
    var isListSeen = false
    /// #3491: the rows that the search left, nil without one.
    var fitting: Set<ProcessIdentity>?

    func marks(for rows: [ProcessRow]) -> ProcessRowMarks {
        guard !isGap else { return ProcessRowMarks() }
        var marks = marks
        marks.take(rows, after: last, round: round, off: off)
        return marks
    }
}

/// The fill of a row and what stands on it, for the theme that is on.
struct ProcessRowPaint {
    static let leastContrast = 4.5
    let fill: NSColor, text: NSColor, dim: NSColor

    @MainActor static func all() -> [ProcessRowKind: ProcessRowPaint] {
        let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary), ground = NSColor(Neon.card)
        let isDark = luminance(text) > luminance(ground)
        return Dictionary(uniqueKeysWithValues: (ProcessRowKind.allCases + ProcessRowKind.ofPages + ProcessRowKind.highlights).map { kind in
            let light = color(kind.rgb), fill = isDark ? darkened(light, kind.dark, under: text) : light
            let shown = contrast(text, fill) >= leastContrast ? text
                : contrast(.black, fill) >= contrast(.white, fill) ? NSColor.black : NSColor.white
            return (kind, ProcessRowPaint(fill: fill, text: shown, dim: contrast(dim, fill) >= leastContrast ? dim : shown))
        })
    }

    private static func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    /// The same hue at the brightness that is `share` of the most the text allows.
    private static func darkened(_ light: NSColor, _ dark: (saturation: Double, share: Double), under text: NSColor) -> NSColor {
        let most = max((luminance(text) + 0.05) / (leastContrast + 0.1) - 0.05, 0.02), wanted = most * dark.share
        func at(_ brightness: Double) -> NSColor {
            // Through HSB of sRGB: NSColor's own hue initialiser is of another colour space.
            let h = Double(light.hueComponent) * 6, s = dark.saturation, v = brightness
            func part(_ n: Double) -> CGFloat {
                let k = (n + h).truncatingRemainder(dividingBy: 6)
                return CGFloat(v - v * s * max(0, min(k, 4 - k, 1)))
            }
            return NSColor(srgbRed: part(5), green: part(3), blue: part(1), alpha: 1)
        }
        var low = 0.0, high = 1.0
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if luminance(at(middle)) < wanted { low = middle } else { high = middle }
        }
        return at(low)
    }

    static func luminance(_ color: NSColor) -> Double {
        let c = color.usingColorSpace(.sRGB) ?? color
        func linear(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

/// #3091: the tooltip of the name. Texts of foreign programs are one line each. Arguments are not in it: the cell puts them under
/// it when it is about to be shown, while "Arguments in the Tip" is on (#3233).
enum ProcessNameTip {
    static func text(_ row: ProcessRow, _ kind: ProcessRowKind?, service: String? = nil) -> String {
        func line(_ name: String, _ text: String) -> String { "\(name): \(ProcessText.shown(String(text.prefix(1_024))))" }
        var lines: [String] = []
        if let path = row.path { lines.append(line("Path", path)) }
        lines.append(line("User", row.user ?? "\(row.userID)"))
        if let kind { lines.append(line(kind.name, kind.meaning)) }
        let hung = ProcessRowKind.notResponding
        if row.isNotResponding, kind != hung { lines.append(line(hung.name, hung.meaning)) }        // #3369: another colour won
        if let app = row.facts.responsible.value, app.pid != row.id.pid {
            lines.append(line("Responsible app", app.name.map { "\($0) (\(app.pid))" } ?? "PID \(app.pid)"))
        }
        if let service { lines.append(line("Service", service)) }       // #3232
        if let bundle = row.facts.bundle.value, let name = bundle.name {
            lines.append(line("Bundle", ([name] + [bundle.version, bundle.identifier.map { "(\($0))" }].compactMap { $0 }).joined(separator: " ")))
        }
        // #3095: its lines stay lines. Whoever wrote the file: other signs without a picture are shown as nothing but a space.
        if let comment = row.comment {
            let cut = comment.count > 1_024 ? comment.prefix(1_024) + "\u{2026}" : comment[...]
            lines += ["Comment:"] + cut.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { ProcessText.shown(String($0)) }
        }
        return lines.joined(separator: "\n")
    }
}
