import Foundation

struct AddressParser {
    private let tokens: [AddressToken]
    private let end: Int
    private var at = 0
    private var depth = 0
    private var parts = 0
    private var pointers = 0
    private(set) var steps = 0

    init(_ tokens: [AddressToken], end: Int) { (self.tokens, self.end) = (tokens, end) }

    private var next: AddressToken? { at < tokens.count ? tokens[at] : nil }
    /// Where something is missing.
    private var gap: Range<Int> { (next?.range.lowerBound ?? end)..<(next?.range.lowerBound ?? end) }

    mutating func whole(_ takes: AddressText.Takes) throws(AddressMistake) -> AddressText.Tree {
        let start = try sum()
        guard let token = next else { return .one(start) }
        guard token.kind == .dots, takes == .range else { throw leftOver(token) }
        at += 1
        let end = try sum()
        if let token = next { throw leftOver(token) }
        return .range(start, end)
    }

    /// What stands where a sign or the end belongs.
    private func leftOver(_ token: AddressToken) -> AddressMistake {
        switch token.kind {
        case .dots: AddressMistake(reason: .rangeNotHere, range: token.range)
        case .close: AddressMistake(reason: .strayBracket, range: token.range)
        default: AddressMistake(reason: .signMissing, range: gap)
        }
    }

    private mutating func sum() throws(AddressMistake) -> AddressPart {
        if let token = next, token.kind == .plus { throw AddressMistake(reason: .plusFirst, range: token.range) }
        let from = gap.lowerBound
        var terms: [AddressTerm] = []
        while terms.isEmpty || next?.kind == .plus || next?.kind == .minus {
            var isMinus = false, signs = 0
            while let kind = next?.kind, kind == .plus || kind == .minus {
                if kind == .minus { isMinus.toggle() }
                (at, signs, steps) = (at + 1, signs + 1, steps + 1)
            }
            let part = try product()
            terms.append(AddressTerm(part: part, isMinus: isMinus, canBeEnd: !terms.isEmpty && signs == 1 && isMinus))
        }
        if terms.count == 1, let only = terms.first, !only.isMinus { return only.part }
        return AddressPart(kind: .sum(terms), range: from..<(terms.last?.part.range.upperBound ?? from))
    }

    private mutating func product() throws(AddressMistake) -> AddressPart {
        let first = try factor()
        var factors = [first]
        while next?.kind == .times {
            at += 1
            factors.append(try factor())
        }
        guard factors.count > 1 else { return first }
        return AddressPart(kind: .product(factors), range: first.range.lowerBound..<(factors.last ?? first).range.upperBound)
    }

    private mutating func factor() throws(AddressMistake) -> AddressPart {
        steps += 1
        guard let token = next else { throw AddressMistake(reason: .valueMissing, range: gap) }
        switch token.kind {
        case .open(let isPointer): return try bracket(token, isPointer)
        case .word, .quoted, .register: break
        case .bang, .dot: throw AddressMistake(reason: .nameMissing, range: gap)
        case .plus, .minus, .times, .dots, .close: throw AddressMistake(reason: .valueMissing, range: gap)
        }
        parts += 1
        guard parts <= AddressText.partLimit else {
            throw AddressMistake(reason: .tooManyParts(limit: AddressText.partLimit), range: token.range)
        }
        if case .register(let name) = token.kind {
            guard !name.isEmpty else { throw AddressMistake(reason: .registerMissing, range: token.range) }
            at += 1
            return AddressPart(kind: .register(name), range: token.range)
        }
        guard let first = try piece() else { throw AddressMistake(reason: .nameMissing, range: gap) }
        if let joint = next?.kind, joint == .bang || joint == .dot {
            at += 1
            guard let name = try piece() else { throw AddressMistake(reason: .nameMissing, range: gap) }
            return AddressPart(kind: .name(AddressName(owner: first, isSymbolOnly: joint == .bang, name: name)),
                               range: first.range.lowerBound..<name.range.upperBound)
        }
        return AddressPart(kind: first.isQuoted ? Self.name(first) : try Self.word(first), range: first.range)
    }

    private mutating func bracket(_ open: AddressToken, _ isPointer: Bool) throws(AddressMistake) -> AddressPart {
        guard depth < AddressText.depthLimit else {
            throw AddressMistake(reason: .tooDeep(limit: AddressText.depthLimit), range: open.range)
        }
        (at, depth) = (at + 1, depth + 1)
        if isPointer { pointers += 1 }
        let number = pointers, inner = try sum()
        guard let close = next else { throw AddressMistake(reason: .openBracket, range: open.range) }
        guard close.kind == .close(isPointer: isPointer) else { throw leftOver(close) }
        (at, depth) = (at + 1, depth - 1)
        return AddressPart(kind: isPointer ? .pointer(inner, number: number) : .group(inner),
                           range: open.range.lowerBound..<close.range.upperBound)
    }

    private mutating func piece() throws(AddressMistake) -> AddressName.Piece? {
        guard let token = next else { return nil }
        let (text, isQuoted): (String, Bool)
        switch token.kind {
        case .word(let word): (text, isQuoted) = (word, false)
        case .quoted(let name, _): (text, isQuoted) = (name, true)
        default: return nil
        }
        guard !text.isEmpty else { throw AddressMistake(reason: .emptyQuotes, range: token.range) }
        at += 1
        return AddressName.Piece(text: text, isQuoted: isQuoted, range: token.range)
    }

    private static func name(_ piece: AddressName.Piece) -> AddressPart.Kind {
        .name(AddressName(owner: nil, isSymbolOnly: false, name: piece))
    }

    private static func word(_ piece: AddressName.Piece) throws(AddressMistake) -> AddressPart.Kind {
        let hasMark = ["#", "0x", "0X"].contains { piece.text.hasPrefix($0) }, bare = hasMark ? nil : piece.text
        let range = piece.range
        switch PlaceWord(piece.text) {
        case .number(let number): return .number(number, bare: bare)
        case .tooLarge: return .number(nil, bare: bare)
        case .unfinished: throw AddressMistake(reason: .unfinishedNumber, range: range.upperBound..<range.upperBound)
        case .notDecimal: throw AddressMistake(reason: .notDecimal, range: range)
        case .program: return name(piece)
        case .name:
            guard !isDivision(piece.text) else { throw AddressMistake(reason: .noSuchSign, range: range) }
            return name(piece)
        }
    }

    /// "10/2", but not a path.
    static func isDivision(_ word: String) -> Bool {
        word.contains("/") && word.split(separator: "/").allSatisfy {
            switch PlaceWord(String($0)) {
            case .number, .tooLarge: true
            default: false
            }
        }
    }
}
