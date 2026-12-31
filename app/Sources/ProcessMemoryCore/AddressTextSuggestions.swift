import Foundation

public struct AddressSuggestion: Equatable, Sendable, PointerMapPrivate {
    /// To put in place of the range, with quotes where they are needed.
    public let text: String
    /// For drawing: a stranger's name with its hidden signs written out.
    public let shown: String
    public let kind: AddressMatch.Kind
}

public struct AddressSuggestions: Equatable, Sendable, PointerMapPrivate {
    /// What a chosen one takes the place of: the word around the caret.
    public let range: Range<Int>
    /// The best first, `AddressText.rowLimit` at most.
    public let rows: [AddressSuggestion]
}

public extension AddressText {
    /// Names for the word at the caret (in UTF-16). Nil where no name can stand or nothing is typed yet. A text that is not
    /// finished has them too: only what is before the caret counts.
    func suggestions(at caret: Int, with names: any AddressNames) -> AddressSuggestions? {
        // Read again, since a tree has no unfinished words. Bounded by `lengthLimit`.
        let tokens = AddressLexer(text).tokens
        let last = tokens.lastIndex { $0.range.lowerBound < caret }
        guard let last, caret <= tokens[last].range.upperBound else { return nil }
        var token = tokens[last], word = "", isQuoted = false, joint = last - 1
        var range = token.range
        switch token.kind {
        case .word:
            word = part(token.range.lowerBound..<caret)
            switch PlaceWord(part(token.range)) {
            case .number, .tooLarge: guard !word.hasPrefix("0x"), !word.hasPrefix("0X"), !word.hasPrefix("#") else { return nil }
            case .unfinished, .notDecimal: return nil
            case .program, .name: break
            }
        case .quoted(_, let isClosed):
            // Behind the closing quote the name is finished.
            guard !isClosed || caret < token.range.upperBound else { return nil }
            isQuoted = true
            word = part(token.range.lowerBound + 1..<max(caret, token.range.lowerBound + 1)).replacing("\"\"", with: "\"")
            // An open quote reaches to the end of the text, so the rest of the text would go with it.
            if !isClosed { range = token.range.lowerBound..<caret }
        case .bang, .dot:
            joint = last
            // "module!" with a word behind the caret: that word is replaced.
            if last + 1 < tokens.count, tokens[last + 1].range.lowerBound == caret {
                token = tokens[last + 1]
                range = if case .word = token.kind { token.range } else { caret..<caret }
            } else {
                range = caret..<caret
            }
        default: return nil
        }
        if joint > 0, tokens[joint].kind == .bang || tokens[joint].kind == .dot {
            guard let owner = Self.piece(tokens[joint - 1]) else { return nil }
            let isSymbolOnly = tokens[joint].kind == .bang
            let found = names.candidates(for: word, in: owner.library).filter { $0.kind == .symbol || !isSymbolOnly && $0.kind == .segment }
            return AddressSuggestions(range: range, rows: Self.rows([(word, "", found)], isInside: true, isQuoted: isQuoted))
        }
        guard !word.isEmpty else { return nil }
        var groups = [(word, "", names.candidates(for: word, in: nil))]
        // "libfoo.dylib.st": inside of the module too.
        if !isQuoted, let dot = word.unicodeScalars.lastIndex(of: "."), dot != word.startIndex {
            let left = String(word.unicodeScalars[..<dot]), library: PlaceLibrary = left == PlaceText.program ? .program : .named(left)
            if !names.modules(library).matches.isEmpty {
                let right = String(word.unicodeScalars[word.unicodeScalars.index(after: dot)...])
                groups.append((right, left + ".", names.candidates(for: right, in: library)))
            }
        }
        return AddressSuggestions(range: range, rows: Self.rows(groups, isInside: false, isQuoted: isQuoted))
    }

    private func part(_ range: Range<Int>) -> String {
        String(decoding: Array(text.utf16.dropFirst(range.lowerBound).prefix(range.count)), as: UTF16.self)
    }

    private static func piece(_ token: AddressToken) -> AddressName.Piece? {
        switch token.kind {
        case .word(let word): AddressName.Piece(text: word, isQuoted: false, range: token.range)
        case .quoted(let name, _): AddressName.Piece(text: name, isQuoted: true, range: token.range)
        default: nil
        }
    }

    private static func rows(_ groups: [(typed: String, before: String, matches: [AddressMatch])], isInside: Bool,
                             isQuoted: Bool) -> [AddressSuggestion] {
        struct Row { let rate: Int, match: AddressMatch, text: String }
        var rows: [Row] = []
        for (typed, before, matches) in groups {
            for match in matches.prefix(candidateLimit) {
                guard let rate = rate(match, typed), let written = written(match.name) else { continue }
                // In quotes it stays in quotes, as the eye is there.
                rows.append(Row(rate: rate, match: match, text: before + (isQuoted ? quoted(match.name) : written)))
            }
        }
        rows.sort {
            ($0.rate, $0.match.kind.rawValue, $0.text.utf8.count, $0.text, $0.match.value)
                < ($1.rate, $1.match.kind.rawValue, $1.text.utf8.count, $1.text, $1.match.value)
        }
        // A text that several have is a question right after it is chosen: the module in front answers it before.
        let uses = Dictionary(rows.map { ($0.text, 1) }, uniquingKeysWith: +)
        var seen: Set<String> = [], result: [AddressSuggestion] = []
        for row in rows where result.count < rowLimit {
            let isShared = !isInside && uses[row.text] ?? 0 > 1 || !isInside && (row.match.kind == .segment || row.match.kind == .element)
            let isBehindDot = groups.count > 1 && row.text.hasPrefix(groups[1].before) && row.match.kind != .module
            let text = isShared && !isBehindDot ? whole(row.match) ?? row.text : row.text
            if seen.insert(text).inserted {
                result.append(AddressSuggestion(text: text, shown: ImageReadable.shown(text), kind: row.match.kind))
            }
        }
        return result
    }

    /// The lower, the better. Nil: does not hold what is typed.
    private static func rate(_ match: AddressMatch, _ typed: String) -> Int? {
        func rate(_ name: String) -> Int? {
            if name == typed { return 0 }
            if name.hasPrefix(typed) { return 1 }
            let small = name.lowercased(), typed = typed.lowercased()
            if small.hasPrefix(typed) { return 2 }
            guard let place = small.range(of: typed)?.lowerBound else { return nil }
            // At the start of a word inside the name.
            return place > small.startIndex && !(small[small.index(before: place)].isLetter) ? 3 : 4
        }
        let whole = rate(match.name)
        guard match.kind == .module, let last = rate(PlaceLibraries.lastPart(match.name)) else { return whole }
        return min(last, whole ?? last)
    }
}
