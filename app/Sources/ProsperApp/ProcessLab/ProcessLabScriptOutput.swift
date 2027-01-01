import Foundation

/// #3537: what a script printed: the newest lines. It can hold what was read from a program, so its printed form is its size.
struct ProcessLabScriptOutput: Sendable {
    static let mostLines = 10_000, mostBytes = 1_000_000, longestLine = 4_096

    /// Lines before `first` are gone already; they leave the array many at a time.
    private var all: [String] = []
    private var first = 0
    private(set) var bytes = 0
    /// Older lines went to make room.
    private(set) var isCut = false
    /// How many lines went, so that those on screen can stay where they are.
    private(set) var gone = 0

    var lines: ArraySlice<String> { all[first...] }
    /// To be shown above the lines.
    var notice: String? { isCut ? "Older lines are gone: the output keeps the newest 10,000 lines and 1 MB." : nil }

    /// One `print`; each line of it counts. `words` gets a line that is short already.
    mutating func add(text: String, _ words: (String) -> String = { $0 }) {
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) { add(line: words(Self.short(line))) }
    }

    /// What came later.
    mutating func add(_ later: ProcessLabScriptOutput) {
        for line in later.lines { add(line: line) }
        if later.isCut { isCut = true }
        gone += later.gone   // those went before they came here
    }

    private mutating func add(line: String) {
        all.append(line)
        bytes += line.utf8.count + 1
        while all.count - first > Self.mostLines || bytes > Self.mostBytes {
            bytes -= all[first].utf8.count + 1
            all[first] = ""
            first += 1
            gone += 1
            isCut = true
        }
        if first > Self.mostLines {
            all.removeFirst(first)
            first = 0
        }
    }

    /// By scalars: one character can be made of any number of them.
    private static func short(_ line: Substring) -> String {
        let scalars = line.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: longestLine, limitedBy: scalars.endIndex), end < scalars.endIndex else { return String(line) }
        return String(scalars[..<scalars.index(before: end)]) + "…"
    }
}

extension ProcessLabScriptOutput: CustomStringConvertible, CustomReflectable {
    var description: String { "output of \(lines.count) lines, \(bytes) bytes" }
    var customMirror: Mirror { Mirror(self, children: ["sizes": description]) }
}
