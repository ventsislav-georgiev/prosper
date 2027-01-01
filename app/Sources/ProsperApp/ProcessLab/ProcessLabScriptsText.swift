import AppKit

// #3546: the text of one script: its lines, what stands in them, and the line of an error.

/// What a place in a script is, for its colour.
enum ProcessLabScriptsKind: CaseIterable { case word, text, number, note, call }

/// What a line leaves open for the next one.
enum ProcessLabScriptsOpen: Equatable {
    case nothing
    /// `[==[` with so many signs between; a note when `--` stood in front.
    case long(Int, isNote: Bool)
    /// A text in quotes that goes on behind a `\` at the end of the line.
    case quote(unichar)
}

/// Reads one line at a time. The words are those of the language, the names those of the calls a script has.
struct ProcessLabScriptsReader {
    typealias Span = (range: NSRange, kind: ProcessLabScriptsKind)
    static let words: Set<String> = ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local", "nil", "not", "or",
                                     "repeat", "return", "then", "true", "until", "while"]
    /// Behind it a line has no colours: one of 1 MB would be drawn very slowly. What it leaves open is still right.
    static let longestLine = 20_000
    let calls: Set<String>

    /// `line`, whose first sign is at `start` of the text. `found`: nil when only what it leaves open is asked.
    func read(_ line: [unichar], from open: ProcessLabScriptsOpen, at start: Int = 0, found: ((Span) -> Void)? = nil) -> ProcessLabScriptsOpen {
        var at = 0, open = open
        let count = line.count
        func tell(_ from: Int, _ to: Int, _ kind: ProcessLabScriptsKind) {
            let end = min(to, Self.longestLine)
            if from < end { found?((NSRange(location: start + from, length: end - from), kind)) }
        }
        func sign(_ place: Int) -> unichar { place < count ? line[place] : 0 }
        /// The place behind `]==]`, or nil.
        func end(of level: Int, from: Int) -> Int? {
            var place = from
            while place < count {
                if line[place] == Self.close {
                    var next = place + 1
                    while sign(next) == Self.equal { next += 1 }
                    if sign(next) == Self.close, next - place - 1 == level { return next + 1 }
                    place = max(next, place + 1)
                } else { place += 1 }
            }
            return nil
        }
        /// How many `=` stand in the `[==[` that begins here, or nil.
        func level(at place: Int) -> Int? {
            guard sign(place) == Self.open else { return nil }
            var next = place + 1
            while sign(next) == Self.equal { next += 1 }
            return sign(next) == Self.open ? next - place - 1 : nil
        }
        func quoted(_ quote: unichar, from: Int, shownFrom: Int) -> ProcessLabScriptsOpen {
            var place = from
            while place < count {
                let now = line[place]
                if now == Self.back {
                    // The break of the line is the last one or two of it.
                    if place + 1 >= count || Self.isBreak(sign(place + 1)) { tell(shownFrom, count, .text); at = count; return .quote(quote) }
                    place += 2
                } else if now == quote || Self.isBreak(now) {
                    at = now == quote ? place + 1 : count
                    tell(shownFrom, min(place + 1, count), .text)
                    return .nothing
                } else { place += 1 }
            }
            tell(shownFrom, count, .text)
            at = count
            return .nothing
        }

        switch open {
        case .nothing: break
        case .long(let level, let isNote):
            let place = end(of: level, from: 0)
            tell(0, place ?? count, isNote ? .note : .text)
            guard let place else { return open }
            (at, open) = (place, .nothing)
        case .quote(let quote):
            open = quoted(quote, from: 0, shownFrom: 0)
            if open != .nothing { return open }
        }
        while at < count {
            let now = line[at], from = at
            if now == Self.minus, sign(at + 1) == Self.minus {
                guard let level = level(at: at + 2) else { tell(from, count, .note); return .nothing }
                let place = end(of: level, from: at + level + 4)
                tell(from, place ?? count, .note)
                guard let place else { return .long(level, isNote: true) }
                at = place
            } else if let level = level(at: at) {
                let place = end(of: level, from: at + level + 2)
                tell(from, place ?? count, .text)
                guard let place else { return .long(level, isNote: false) }
                at = place
            } else if now == 34 || now == 39 {
                let left = quoted(now, from: at + 1, shownFrom: at)
                if left != .nothing { return left }
            } else if Self.isDigit(now) || now == Self.point && Self.isDigit(sign(at + 1)) {
                let isHex = now == 48 && (sign(at + 1) | 32) == 120
                at += isHex ? 2 : 1
                while at < count {
                    let next = line[at], before = line[at - 1] | 32
                    guard Self.isDigit(next) || Self.isLetter(next) || next == Self.point || (next == Self.minus || next == 43) && before == (isHex ? 112 : 101) else { break }
                    at += 1
                }
                tell(from, at, .number)
            } else if Self.isLetter(now) {
                while at < count, Self.isLetter(line[at]) || Self.isDigit(line[at]) { at += 1 }
                // A field of a table may be called as a call is.
                let isField = from > 0 && (line[from - 1] == Self.point || line[from - 1] == 58) && !(from > 1 && line[from - 2] == Self.point)
                guard found != nil, at - from <= 64 else { continue }
                let name = String(utf16CodeUnits: Array(line[from..<at]), count: at - from)
                if Self.words.contains(name) { tell(from, at, .word) } else if !isField, calls.contains(name) { tell(from, at, .call) }
            } else { at += 1 }
        }
        return .nothing
    }

    private static let minus: unichar = 45, point: unichar = 46, equal: unichar = 61, open: unichar = 91, back: unichar = 92, close: unichar = 93
    private static func isBreak(_ sign: unichar) -> Bool { sign == 10 || sign == 13 || sign == 0x85 || sign == 0x2028 || sign == 0x2029 }
    private static func isDigit(_ sign: unichar) -> Bool { sign >= 48 && sign <= 57 }
    private static func isLetter(_ sign: unichar) -> Bool { sign >= 97 && sign <= 122 || sign >= 65 && sign <= 90 || sign == 95 }
}

/// The text, which the view shows, and for each of its lines where it begins and what it leaves open. A change reads the lines
/// it touched again, and those behind them only as long as what is left open differs. The colours themselves are made when a line
/// is drawn.
@MainActor
final class ProcessLabScriptsText: NSObject, NSTextStorageDelegate {
    let storage = NSTextStorage()
    /// The steps of this text alone.
    let undo = UndoManager()
    /// Goes up with each change.
    private(set) var version = 0
    /// The font and the colour of what has none of its own.
    var looks: [NSAttributedString.Key: Any] = [:] { didSet { storage.setAttributes(looks, range: NSRange(location: 0, length: storage.length)) } }
    /// How many lines were read since the beginning, for the rows.
    private(set) var readLines = 0
    /// The line of the error, from 0. It moves with the lines in front of it, and goes when it is changed itself.
    private(set) var marked: Int?
    /// By the person, not by `put`.
    var onChange: () -> Void = {}
    /// These signs have to be drawn again, besides those typed.
    var onLook: (NSRange) -> Void = { _ in }
    var onMark: () -> Void = {}

    private let reader: ProcessLabScriptsReader
    private var starts = [0]
    private var opens = [ProcessLabScriptsOpen.nothing]
    private var isPut = false
    private var drawn: (line: Int, spans: [ProcessLabScriptsReader.Span])?

    init(calls: [ProcessLabScriptCall]) {
        reader = ProcessLabScriptsReader(calls: Set(calls.map { $0.name.split(separator: ".").first.map(String.init) ?? $0.name } + calls.map(\.name)))
        super.init()
        storage.delegate = self
    }

    var string: String { storage.string }
    var lineCount: Int { starts.count }

    /// A text from the disk: no step to undo leads behind it.
    func put(_ text: String) {
        isPut = true
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: NSAttributedString(string: text, attributes: looks))
        isPut = false
        undo.removeAllActions()
        mark(nil)
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated { changed(range, delta) }
    }

    // MARK: lines

    /// The line that holds this sign, from 0.
    func line(at place: Int) -> Int {
        var low = 0, high = starts.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= place { low = middle } else { high = middle }
        }
        return low
    }

    /// With its break; empty for a line that is not there.
    func range(ofLine line: Int) -> NSRange {
        guard starts.indices.contains(line) else { return NSRange(location: storage.length, length: 0) }
        return NSRange(location: starts[line], length: (line + 1 < starts.count ? starts[line + 1] : storage.length) - starts[line])
    }

    private func changed(_ range: NSRange, _ delta: Int) {
        version += 1
        drawn = nil
        let text = storage.mutableString, oldEnd = NSMaxRange(range) - delta
        // One sign more on each side: a \r and a \n become one break, or two.
        let first = line(at: max(0, range.location - 1)), last = min(starts.count - 1, line(at: min(oldEnd + 1, max(oldEnd, storage.length - delta))))
        let oldNext = last + 1 < starts.count ? starts[last + 1] : nil
        let end = oldNext.map { $0 + delta } ?? storage.length
        var fresh: [Int] = [], left: [ProcessLabScriptsOpen] = [], place = starts[first], open = first > 0 ? opens[first - 1] : .nothing
        while true {
            var next = 0
            if place < text.length { text.getLineStart(nil, end: &next, contentsEnd: nil, for: NSRange(location: place, length: 0)) } else { next = place }
            fresh.append(place)
            open = read(NSRange(location: place, length: next - place), open)
            left.append(open)
            // The last break of the text begins one more line, an empty one.
            if next >= end, oldNext != nil || next == place || !isBreak(text, next - 1) { break }
            place = next
        }
        let before = opens[last], oldCount = last - first + 1
        // The lines that are not as they were: not one in front of which whole lines went.
        let from = line(at: range.location), isWhole = oldEnd > range.location && starts[from] == range.location && starts[line(at: oldEnd)] == oldEnd
        let touched = from...max(from, line(at: isWhole ? oldEnd - 1 : oldEnd))
        if let marked, marked >= touched.lowerBound {
            self.marked = touched.contains(marked) ? nil : marked + fresh.count - oldCount
        }
        starts.replaceSubrange(first...last, with: fresh)
        opens.replaceSubrange(first...last, with: left)
        if delta != 0 { for at in (first + fresh.count)..<max(first + fresh.count, starts.count) { starts[at] += delta } }
        // What follows, as long as it begins in another way than before.
        var at = first + fresh.count, was = before
        let behind = at
        while at < starts.count, open != was {
            was = opens[at]
            open = read(self.range(ofLine: at), open)
            opens[at] = open
            at += 1
        }
        if at > behind { onLook(NSRange(location: starts[behind], length: (at < starts.count ? starts[at] : storage.length) - starts[behind])) }
        onMark()
        if !isPut { onChange() }
    }

    private func isBreak(_ text: NSString, _ place: Int) -> Bool {
        guard place >= 0, place < text.length else { return false }
        let sign = text.character(at: place)
        return sign == 10 || sign == 13 || sign == 0x85 || sign == 0x2028 || sign == 0x2029
    }

    private func read(_ range: NSRange, _ open: ProcessLabScriptsOpen, found: ((ProcessLabScriptsReader.Span) -> Void)? = nil) -> ProcessLabScriptsOpen {
        readLines += 1
        return reader.read(signs(range), from: open, at: range.location, found: found)
    }

    /// A copy of the whole text, to be read elsewhere.
    var signs: [unichar] { signs(NSRange(location: 0, length: storage.length)) }

    private func signs(_ range: NSRange) -> [unichar] {
        guard range.length > 0, NSMaxRange(range) <= storage.length else { return [] }
        var all = [unichar](repeating: 0, count: range.length)
        storage.mutableString.getCharacters(&all, range: range)
        return all
    }

    // MARK: for the eye

    /// What a line has, in order.
    func spans(ofLine line: Int) -> [ProcessLabScriptsReader.Span] {
        if let drawn, drawn.line == line { return drawn.spans }
        guard starts.indices.contains(line) else { return [] }
        var spans: [ProcessLabScriptsReader.Span] = []
        let range = range(ofLine: line)
        _ = reader.read(signs(range), from: line > 0 ? opens[line - 1] : .nothing, at: range.location) { spans.append($0) }
        drawn = (line, spans)
        return spans
    }

    /// The kind of this sign, and how far it goes on alike.
    func look(at place: Int) -> (kind: ProcessLabScriptsKind?, range: NSRange) {
        let line = line(at: place), all = range(ofLine: line)
        var from = all.location
        for span in spans(ofLine: line) {
            if place < span.range.location { return (nil, NSRange(location: from, length: span.range.location - from)) }
            if place < NSMaxRange(span.range) { return (span.kind, span.range) }
            from = NSMaxRange(span.range)
        }
        return (nil, NSRange(location: from, length: max(1, NSMaxRange(all) - from)))
    }

    /// `line` from 1, as an error names it; nil: no error.
    func mark(_ line: Int?) {
        let new = line.flatMap { $0 > 0 ? min($0, lineCount) - 1 : nil }
        guard new != marked else { return }
        marked = new
        onMark()
    }
}

/// Ours, the same in every theme: a dark and a light set, each on its own ground. Each has seven times the light of its ground or
/// the other way round, on the mark of an error more than four and a half times.
struct ProcessLabScriptsColours {
    let ground: NSColor, text: NSColor, mark: NSColor, chosen: NSColor
    private let kinds: [ProcessLabScriptsKind: NSColor]

    static let dark = Self(ground: rgb(0x14171E), text: rgb(0xE6E9EF), mark: rgb(0x4A1C26), chosen: rgb(0x2C3548),
                           kinds: [.word: rgb(0x7FB4FF), .text: rgb(0x9BDB8A), .number: rgb(0xFFC27A), .note: rgb(0xA9B1BF), .call: rgb(0xE0A8FF)])
    static let light = Self(ground: rgb(0xFFFFFF), text: rgb(0x1A1C20), mark: rgb(0xFFE0E0), chosen: rgb(0xD5E1F5),
                            kinds: [.word: rgb(0x0A3F9C), .text: rgb(0x1B5E20), .number: rgb(0x8A3B00), .note: rgb(0x4F5661), .call: rgb(0x6A1B9A)])

    subscript(_ kind: ProcessLabScriptsKind?) -> NSColor { kind.flatMap { kinds[$0] } ?? text }

    /// As the theme in use is.
    @MainActor static var now: Self {
        let card = NSColor(Neon.card).usingColorSpace(.sRGB)
        let light = card.map { 0.2126 * $0.redComponent + 0.7152 * $0.greenComponent + 0.0722 * $0.blueComponent } ?? 0
        return light > 0.5 ? Self.light : dark
    }

    private static func rgb(_ all: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(all >> 16 & 255) / 255, green: CGFloat(all >> 8 & 255) / 255, blue: CGFloat(all & 255) / 255, alpha: 1)
    }
}
