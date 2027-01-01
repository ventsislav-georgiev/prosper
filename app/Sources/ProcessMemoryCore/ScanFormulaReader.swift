import Foundation

extension ScanFormula {
    /// `isFirst`: for a first search, which has no `before`.
    public init(_ text: String, type: ValueType, isFirst: Bool = false) throws(FormulaMistake) {
        let tokens = try FormulaLexer.tokens(text)
        var parser = FormulaParser(tokens, end: text.utf16.count, type: type, isFirst: isFirst)
        self = try parser.formula()
    }

    /// #3539: a formula that gives a number, for `OwnType`. It asks for `value` only.
    init(number text: String, type: ValueType) throws(FormulaMistake) {
        let tokens = try FormulaLexer.tokens(text)
        var parser = FormulaParser(tokens, end: text.utf16.count, type: type, isFirst: true)
        self = try parser.formula(givesNumber: true)
    }
}

private struct FormulaToken {
    enum Kind: Equatable {
        /// In small letters.
        case word(String)
        /// Starts with a digit or a point; not looked at yet.
        case number(String)
        case plus, minus, times, over, rest
        case equal, unequal, less, atMost, more, atLeast
        case open, close, comma
    }

    let kind: Kind
    let range: Range<Int>

    var isComparison: Bool {
        switch kind {
        case .equal, .unequal, .less, .atMost, .more, .atLeast: true
        default: false
        }
    }
}

private enum FormulaLexer {
    static func tokens(_ text: String) throws(FormulaMistake) -> [FormulaToken] {
        let scalars = Array(text.unicodeScalars.prefix(ScanFormula.lengthLimit + 1))
        guard scalars.count <= ScanFormula.lengthLimit else {
            throw FormulaMistake(reason: .tooLong(limit: ScanFormula.lengthLimit), range: 0..<text.utf16.count)
        }
        var tokens: [FormulaToken] = [], at = 0, place = 0
        func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }
        func isInWord(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isAlphabetic || isDigit(scalar) || scalar == "_" }
        while at < scalars.count {
            let from = at, start = place, scalar = scalars[at]
            func take() { (at, place) = (at + 1, place + UTF16.width(scalars[at])) }
            /// The sign with the "=" behind it, if there is one.
            func orEqual(_ with: FormulaToken.Kind, _ without: FormulaToken.Kind) -> FormulaToken.Kind {
                guard at < scalars.count, scalars[at] == "=" else { return without }
                take()
                return with
            }
            take()
            if scalar.properties.isWhitespace { continue }
            let kind: FormulaToken.Kind
            switch scalar {
            case "+": kind = .plus
            case "*": kind = .times
            case "/": kind = .over
            case "%": kind = .rest
            case "(": kind = .open
            case ")": kind = .close
            case ",": kind = .comma
            case "=": kind = .equal
            case "<": kind = orEqual(.atMost, .less)
            case ">": kind = orEqual(.atLeast, .more)
            case "!" where at < scalars.count && scalars[at] == "=": kind = orEqual(.unequal, .unequal)
            case _ where AddressLexer.isMinus(scalar): kind = .minus
            case _ where AddressLexer.isHidden(scalar): throw FormulaMistake(reason: .hiddenSign, range: start..<place)
            case _ where isInWord(scalar) || scalar == ".":
                let isNumber = isDigit(scalar) || scalar == "."
                while at < scalars.count, isInWord(scalars[at]) || isNumber && scalars[at] == "." { take() }
                let word = String(String.UnicodeScalarView(scalars[from..<at])).lowercased()
                kind = isNumber ? .number(word) : .word(word)
            default: throw FormulaMistake(reason: .unknownSign, range: start..<place)
            }
            tokens.append(FormulaToken(kind: kind, range: start..<place))
        }
        return tokens
    }
}

/// Reads by the order in `ScanFormula`, and writes down a step as soon as its operands are there.
private struct FormulaParser {
    enum Kind { case whole, decimal, answer }
    enum Place { case value, before, typed(Int), result(Int) }

    /// Something with a value. An answer is always a result.
    struct Part {
        var kind: Kind
        var place: Place
        var range: Range<Int>
    }

    struct Draft {
        let act: ScanFormula.Act
        let how: ScanFormula.Reckoning
        let a: Place, b: Place, to: Place
    }

    enum Function: String {
        case abs, floor, round, sqrt, min, max, bitand, bitor, bitxor, shl, shr

        var takes: Int {
            switch self {
            case .abs, .floor, .round, .sqrt: 1
            case .min, .max, .bitand, .bitor, .bitxor, .shl, .shr: 2
            }
        }
    }

    private let tokens: [FormulaToken]
    private let end: Int
    private let type: ValueType
    private let isFirst: Bool
    /// Of its whole numbers. Those of a decimal type are decimals from the start.
    private let whole: ScanFormula.Reckoning
    private var at = 0, depth = 0
    private var steps: [Draft] = [], numbers: [UInt64] = []
    /// Results that are still needed; they go like a pile. The most of them say how much room there must be.
    private var results = 0, answers = 0, mostResults = 0, mostAnswers = 0
    private var usesValue = false, usesBefore = false

    init(_ tokens: [FormulaToken], end: Int, type: ValueType, isFirst: Bool) {
        (self.tokens, self.end, self.type, self.isFirst, whole) = (tokens, end, type, isFirst, .init(type))
    }

    private var next: FormulaToken? { at < tokens.count ? tokens[at] : nil }
    /// Where something is missing.
    private var gap: Range<Int> { (next?.range.lowerBound ?? end)..<(next?.range.lowerBound ?? end) }

    mutating func formula(givesNumber: Bool = false) throws(FormulaMistake) -> ScanFormula {
        guard !tokens.isEmpty else { throw FormulaMistake(reason: .empty, range: end..<end) }
        var all = try either()
        if let token = next { throw leftOver(token) }
        all = try givesNumber ? Self.number(all) : Self.question(all)
        guard usesValue || usesBefore else { throw FormulaMistake(reason: .asksNothing, range: all.range) }
        let typed = numbers.count
        func row(_ place: Place) -> Int {
            switch place {
            case .value: ScanFormula.valueRow
            case .before: ScanFormula.beforeRow
            case .typed(let number): ScanFormula.firstTyped + number
            case .result(let number): ScanFormula.firstTyped + typed + number
            }
        }
        func answer(_ place: Place) -> Int { if case .result(let number) = place { number } else { 0 } }
        let steps = steps.map { step in
            switch step.act {
            case .both, .either, .turned: ScanFormula.Step(act: step.act, how: step.how, a: answer(step.a), b: answer(step.b), to: answer(step.to))
            case .same, .other, .less, .atMost: ScanFormula.Step(act: step.act, how: step.how, a: row(step.a), b: row(step.b), to: answer(step.to))
            default: ScanFormula.Step(act: step.act, how: step.how, a: row(step.a), b: row(step.b), to: row(step.to))
            }
        }
        let gives = givesNumber ? ScanFormula.Gives(row: row(all.place), how: all.kind == .whole ? whole : .decimal) : nil
        return ScanFormula(type: type, usesBefore: usesBefore, steps: steps, numbers: numbers, results: mostResults, answers: mostAnswers, gives: gives)
    }

    /// What stands where a sign, a closing bracket or the end belongs.
    private func leftOver(_ token: FormulaToken) -> FormulaMistake {
        switch token.kind {
        case .close: FormulaMistake(reason: .strayBracket, range: token.range)
        case .comma: FormulaMistake(reason: .strayComma, range: token.range)
        default: FormulaMistake(reason: .signMissing, range: gap)
        }
    }

    // MARK: Steps

    private static func question(_ part: Part) throws(FormulaMistake) -> Part {
        guard part.kind == .answer else { throw FormulaMistake(reason: .notAQuestion, range: part.range) }
        return part
    }

    private static func number(_ part: Part) throws(FormulaMistake) -> Part {
        guard part.kind != .answer else { throw FormulaMistake(reason: .numberNeeded, range: part.range) }
        return part
    }

    /// `sign` is where the step was typed. The room of its operands is free for the result.
    private mutating func step(_ act: ScanFormula.Act, _ a: Part, _ other: Part? = nil, gives: Kind, sign: Range<Int>) throws(FormulaMistake) -> Part {
        guard steps.count < ScanFormula.stepLimit else {
            throw FormulaMistake(reason: .tooManySteps(limit: ScanFormula.stepLimit), range: sign)
        }
        let b = other ?? a
        for part in [a, b] {
            guard case .result(let number) = part.place else { continue }
            if part.kind == .answer { answers = min(answers, number) } else { results = min(results, number) }
        }
        let to: Place
        if gives == .answer {
            to = .result(answers)
            answers += 1
            mostAnswers = max(mostAnswers, answers)
        } else {
            to = .result(results)
            results += 1
            mostResults = max(mostResults, results)
        }
        steps.append(Draft(act: act, how: a.kind == .whole ? whole : .decimal, a: a.place, b: b.place, to: to))
        return Part(kind: gives, place: to, range: min(a.range.lowerBound, sign.lowerBound)..<max(b.range.upperBound, sign.upperBound))
    }

    private mutating func decimal(_ part: Part, sign: Range<Int>) throws(FormulaMistake) -> Part {
        guard part.kind == .whole else { return part }
        guard case .typed(let number) = part.place else {
            var wide = try step(.widen, part, gives: .decimal, sign: sign)
            wide.range = part.range
            return wide
        }
        let bits = numbers[number]
        return typed((whole == .signed ? Double(Int64(bitPattern: bits)) : Double(bits)).bitPattern, .decimal, part.range)
    }

    private mutating func typed(_ bits: UInt64, _ kind: Kind, _ range: Range<Int>) -> Part {
        numbers.append(bits)
        return Part(kind: kind, place: .typed(numbers.count - 1), range: range)
    }

    /// Two numbers and a sign. `turns`: with the right one first.
    private mutating func pair(_ act: ScanFormula.Act, _ a: Part, _ b: Part, turns: Bool = false, answers: Bool = false,
                               sign: Range<Int>) throws(FormulaMistake) -> Part {
        var a = try Self.number(a), b = try Self.number(b)
        if a.kind != b.kind { (a, b) = (try decimal(a, sign: sign), try decimal(b, sign: sign)) }
        let range = a.range.lowerBound..<b.range.upperBound
        var result = try turns ? step(act, b, a, gives: answers ? .answer : a.kind, sign: sign) : step(act, a, b, gives: answers ? .answer : a.kind, sign: sign)
        result.range = range
        return result
    }

    // MARK: The order

    private mutating func either() throws(FormulaMistake) -> Part {
        var left = try both()
        while let sign = next, sign.kind == .word("or") {
            left = try Self.question(left)
            at += 1
            left = try step(.either, left, Self.question(both()), gives: .answer, sign: sign.range)
        }
        return left
    }

    private mutating func both() throws(FormulaMistake) -> Part {
        var left = try opposite()
        while let sign = next, sign.kind == .word("and") {
            left = try Self.question(left)
            at += 1
            left = try step(.both, left, Self.question(opposite()), gives: .answer, sign: sign.range)
        }
        return left
    }

    private mutating func opposite() throws(FormulaMistake) -> Part {
        guard let first = next, first.kind == .word("not") else { return try comparison() }
        var turns = false
        while next?.kind == .word("not") { (at, turns) = (at + 1, !turns) }
        var part = try Self.question(comparison())
        if turns { part = try step(.turned, part, gives: .answer, sign: first.range) }
        part.range = first.range.lowerBound..<part.range.upperBound
        return part
    }

    private mutating func comparison() throws(FormulaMistake) -> Part {
        let left = try sum()
        guard let sign = next, sign.isComparison else { return left }
        at += 1
        let right = try sum(), result: Part
        switch sign.kind {
        case .unequal: result = try pair(.other, left, right, answers: true, sign: sign.range)
        case .less: result = try pair(.less, left, right, answers: true, sign: sign.range)
        case .atMost: result = try pair(.atMost, left, right, answers: true, sign: sign.range)
        case .more: result = try pair(.less, left, right, turns: true, answers: true, sign: sign.range)
        case .atLeast: result = try pair(.atMost, left, right, turns: true, answers: true, sign: sign.range)
        default: result = try pair(.same, left, right, answers: true, sign: sign.range)
        }
        if let again = next, again.isComparison { throw FormulaMistake(reason: .comparedTwice, range: again.range) }
        return result
    }

    private mutating func sum() throws(FormulaMistake) -> Part {
        var left = try product()
        while let sign = next, sign.kind == .plus || sign.kind == .minus {
            at += 1
            left = try pair(sign.kind == .plus ? .add : .subtract, left, product(), sign: sign.range)
        }
        return left
    }

    private mutating func product() throws(FormulaMistake) -> Part {
        var left = try signed()
        while let sign = next {
            let act: ScanFormula.Act
            switch sign.kind {
            case .times: act = .multiply
            case .over: act = .divide
            case .rest: act = .remainder
            default: return left
            }
            at += 1
            left = try pair(act, left, signed(), sign: sign.range)
        }
        return left
    }

    private mutating func signed() throws(FormulaMistake) -> Part {
        guard let first = next, first.kind == .minus else { return try single() }
        var isMinus = false
        while next?.kind == .minus { (at, isMinus) = (at + 1, !isMinus) }
        var part: Part
        if case .number(let text)? = next?.kind, let range = next?.range {
            // With its sign at once: the lowest Int64 has no opposite.
            at += 1
            part = try typed(text, isMinus: isMinus, range, sign: first.range)
        } else {
            part = try Self.number(single())
            if part.kind == .whole, whole == .unsigned { throw FormulaMistake(reason: .belowZero, range: first.range) }
            if isMinus { part = try step(.negate, part, gives: part.kind, sign: first.range) }
        }
        part.range = first.range.lowerBound..<part.range.upperBound
        return part
    }

    private mutating func single() throws(FormulaMistake) -> Part {
        guard let token = next else { throw FormulaMistake(reason: .valueMissing, range: gap) }
        switch token.kind {
        case .number(let text):
            at += 1
            return try typed(text, isMinus: false, token.range, sign: token.range)
        case .open:
            try goIn(token)
            var inner = try either()
            let close = try goOut(token)
            inner.range = token.range.lowerBound..<close.upperBound
            return inner
        case .word("value"):
            (at, usesValue) = (at + 1, true)
            return Part(kind: whole == .decimal ? .decimal : .whole, place: .value, range: token.range)
        case .word("before"):
            guard !isFirst else { throw FormulaMistake(reason: .nothingBefore, range: token.range) }
            (at, usesBefore) = (at + 1, true)
            return Part(kind: whole == .decimal ? .decimal : .whole, place: .before, range: token.range)
        case .word("and"), .word("or"), .word("not"): throw FormulaMistake(reason: .valueMissing, range: gap)
        case .word(let word):
            guard let function = Function(rawValue: word) else { throw FormulaMistake(reason: .unknownWord, range: token.range) }
            at += 1
            return try call(function, token.range)
        default: throw FormulaMistake(reason: .valueMissing, range: gap)
        }
    }

    // MARK: Brackets and functions

    private mutating func goIn(_ open: FormulaToken) throws(FormulaMistake) {
        guard depth < ScanFormula.depthLimit else {
            throw FormulaMistake(reason: .tooDeep(limit: ScanFormula.depthLimit), range: open.range)
        }
        (at, depth) = (at + 1, depth + 1)
    }

    private mutating func goOut(_ open: FormulaToken) throws(FormulaMistake) -> Range<Int> {
        guard let close = next else { throw FormulaMistake(reason: .openBracket, range: open.range) }
        guard close.kind == .close else { throw leftOver(close) }
        (at, depth) = (at + 1, depth - 1)
        return close.range
    }

    private mutating func call(_ function: Function, _ name: Range<Int>) throws(FormulaMistake) -> Part {
        guard let open = next, open.kind == .open else { throw FormulaMistake(reason: .bracketMissing, range: gap) }
        try goIn(open)
        let a = try Self.number(either())
        var b: Part?
        if function.takes == 2 {
            if next?.kind == .close { throw FormulaMistake(reason: .takes(2), range: gap) }
            if next?.kind == .comma {
                at += 1
                b = try Self.number(either())
            }
        }
        if let comma = next, comma.kind == .comma { throw FormulaMistake(reason: .takes(function.takes), range: comma.range) }
        let close = try goOut(open)
        // Without its second number it did not get past the bracket.
        var result = try apply(function, a, b ?? a, name)
        result.range = name.lowerBound..<close.upperBound
        return result
    }

    private mutating func apply(_ function: Function, _ a: Part, _ b: Part, _ name: Range<Int>) throws(FormulaMistake) -> Part {
        func bits(_ act: ScanFormula.Act) throws(FormulaMistake) -> ScanFormula.Act {
            for part in [a, b] where part.kind != .whole { throw FormulaMistake(reason: .wholeNeeded, range: part.range) }
            return act
        }
        switch function {
        case .abs: return a.kind == .whole && whole == .unsigned ? a : try step(.size, a, gives: a.kind, sign: name)
        case .floor: return a.kind == .whole ? a : try step(.floor, a, gives: .decimal, sign: name)
        case .round: return a.kind == .whole ? a : try step(.round, a, gives: .decimal, sign: name)
        case .sqrt: return try step(.root, decimal(a, sign: name), gives: .decimal, sign: name)
        case .min: return try pair(.lower, a, b, sign: name)
        case .max: return try pair(.higher, a, b, sign: name)
        case .bitand: return try step(bits(.bitAnd), a, b, gives: .whole, sign: name)
        case .bitor: return try step(bits(.bitOr), a, b, gives: .whole, sign: name)
        case .bitxor: return try step(bits(.bitXor), a, b, gives: .whole, sign: name)
        case .shl: return try step(bits(.shiftUp), a, b, gives: .whole, sign: name)
        case .shr: return try step(bits(.shiftDown), a, b, gives: .whole, sign: name)
        }
    }

    // MARK: Numbers

    private mutating func typed(_ text: String, isMinus: Bool, _ range: Range<Int>, sign: Range<Int>) throws(FormulaMistake) -> Part {
        func areDigits(_ text: Substring) -> Bool { text.utf8.allSatisfy { (48...57).contains($0) } }
        let bits: UInt64?
        if text.hasPrefix("0x") {
            let digits = text.dropFirst(2)
            guard !digits.isEmpty else { throw FormulaMistake(reason: .unfinishedNumber, range: range.upperBound..<range.upperBound) }
            guard digits.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw FormulaMistake(reason: .notANumber, range: range)
            }
            guard let number = UInt64(digits, radix: 16) else { throw FormulaMistake(reason: .tooLarge, range: range) }
            bits = number
        } else {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count <= 2, parts.allSatisfy(areDigits), parts.first?.isEmpty == false else {
                throw FormulaMistake(reason: .notANumber, range: range)
            }
            guard parts.last?.isEmpty == false else {
                throw FormulaMistake(reason: .unfinishedNumber, range: range.upperBound..<range.upperBound)
            }
            guard parts.count == 1, whole != .decimal else { return try decimal(text, isMinus: isMinus, range) }
            bits = UInt64(text)
        }
        guard let bits else { throw FormulaMistake(reason: .tooLarge, range: range) }
        switch whole {
        case .decimal:
            let number = type == .float ? Double(Float(bits)) : Double(bits)
            return typed((isMinus ? -number : number).bitPattern, .decimal, range)
        case .unsigned:
            guard !isMinus else { throw FormulaMistake(reason: .belowZero, range: sign) }
            return typed(bits, .whole, range)
        case .signed:
            // One more below zero than above.
            guard bits <= UInt64(Int64.max) + (isMinus ? 1 : 0) else { throw FormulaMistake(reason: .tooLarge, range: range) }
            return typed(isMinus ? 0 &- bits : bits, .whole, range)
        }
    }

    /// The nearest number of the type, as the other rules take it.
    private mutating func decimal(_ text: String, isMinus: Bool, _ range: Range<Int>) throws(FormulaMistake) -> Part {
        let nearest = type == .float ? Float(text).map(Double.init) : Double(text)
        guard let nearest, nearest.isFinite else { throw FormulaMistake(reason: .tooLarge, range: range) }
        if nearest == 0, text.contains(where: { $0 != "0" && $0 != "." }) { throw FormulaMistake(reason: .tooSmall, range: range) }
        return typed((isMinus ? -nearest : nearest).bitPattern, .decimal, range)
    }
}
