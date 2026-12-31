import Foundation

/// Text to put in place of a part of what is typed.
public struct AddressFix: Equatable, Sendable, PointerMapPrivate {
    public let range: Range<Int>
    public let text: String
}

public struct AddressChoice: Equatable, Sendable, PointerMapPrivate {
    /// Means this one and no other.
    public let text: String
    public let value: UInt64
}

public enum AddressOutcome: Equatable, Sendable, PointerMapPrivate {
    case value(UInt64)
    /// The end is behind the start.
    case range(UInt64, UInt64)
    case endBeforeStart(Range<Int>)
    /// Nothing has this name. Three fixes at most, the nearest first.
    case unknown(Range<Int>, word: String, near: [AddressFix])
    /// `count` places have this name; the first `AddressText.rowLimit` can be chosen from.
    case several(Range<Int>, word: String, [AddressChoice], count: Int)
    /// The bracket that leads nowhere, counted from 1 by where they open, and the address in it.
    case unreadable(Range<Int>, bracket: Int, at: UInt64)
    case loading(Range<Int>)
    /// No address: below zero, or over 64 bits.
    case outside(Range<Int>, isBelow: Bool)
    /// A register while the program runs.
    case notStopped(Range<Int>)
    case empty
    case mistake(AddressMistake, fix: AddressFix?)
}

public struct AddressResult: Equatable, Sendable, PointerMapPrivate {
    public let outcome: AddressOutcome
    /// Words that were taken as numbers though something has that name. The text of each gives the name.
    public let taken: [AddressFix]
    /// False while names still arrive: another place with the same name can turn up.
    public let isSettled: Bool
}

public extension AddressText {
    static let nearLimit = 3
    static let rowLimit = 20
    static let similarLimit = 500
    static let candidateLimit = 2_000
    /// How many dots of a word without quotes are tried as the end of the module's name.
    static let dotLimit = 16

    /// Asks each name and each bracket once. When something was still loading, ask again later: the text is not read again.
    func workedOut(with names: any AddressNames) -> AddressResult {
        if let mistake { return AddressResult(outcome: .mistake(mistake, fix: fix(mistake, names)), taken: [], isSettled: true) }
        guard let tree else { return AddressResult(outcome: .empty, taken: [], isSettled: true) }
        var work = AddressWork(self, names)
        let outcome: AddressOutcome
        do throws(AddressStop) { outcome = try work.whole(tree) } catch { outcome = error.outcome }
        let isLoading = if case .loading = outcome { true } else { false }
        return AddressResult(outcome: outcome, taken: work.taken, isSettled: work.isSettled && !isLoading)
    }

    /// "My Game+10": two words with nothing between them, until one knows that name.
    private func fix(_ mistake: AddressMistake, _ names: any AddressNames) -> AddressFix? {
        switch mistake.reason {
        case .signMissing, .valueMissing, .nameMissing, .noSuchSign, .strayBracket, .rangeNotHere:
            unquoted(around: mistake.range.lowerBound, names)
        default: nil
        }
    }

    /// A name with signs in it that was typed without quotes and goes over this place.
    internal func unquoted(around place: Int, _ names: any AddressNames) -> AddressFix? {
        var starts: [String.UnicodeScalarView.Index] = [], at = 0, isStart = true, isBehindDot = false
        let scalars = text.unicodeScalars
        for index in scalars.indices where at <= place {
            let scalar = scalars[index]
            at += UTF16.width(scalar)
            defer { isBehindDot = scalar == "." }
            if isBehindDot && scalar == "." || scalar.properties.isWhitespace || AddressLexer.isMinus(scalar) || "+*([".unicodeScalars.contains(scalar) {
                isStart = true
            } else if isStart {
                starts.append(index)
                isStart = false
            }
        }
        for start in starts.suffix(8) {
            let rest = String(scalars[start...]), from = scalars[..<start].reduce(0) { $0 + UTF16.width($1) }
            guard let name = names.beginning(of: rest), !name.isEmpty, rest.utf16.starts(with: name.utf16),
                  from + name.utf16.count > place, let written = Self.written(name) else { continue }
            return AddressFix(range: from..<from + name.utf16.count, text: written)
        }
        return nil
    }
}

struct AddressStop: Error {
    let outcome: AddressOutcome

    init(_ outcome: AddressOutcome) { self.outcome = outcome }

    var isLoading: Bool { if case .loading = outcome { true } else { false } }
}

/// 128 bits hold any sum here; a product that leaves them is no address in any case.
struct AddressWork {
    private let text: AddressText
    private let names: any AddressNames
    private(set) var taken: [AddressFix] = []
    private(set) var isSettled = true

    init(_ text: AddressText, _ names: any AddressNames) { (self.text, self.names) = (text, names) }

    mutating func whole(_ tree: AddressText.Tree) throws(AddressStop) -> AddressOutcome {
        switch tree {
        case .one(let part):
            guard text.takes == .range, case .sum(let terms) = part.kind, terms.contains(where: \.canBeEnd) else {
                return .value(try Self.address(try value(part), part.range))
            }
            let values = try self.values(terms.map(\.part)), signed = zip(terms, values).map { $0.isMinus ? -$1 : $1 }
            // The first minus with an address on both sides of it, the second behind the first.
            for (at, term) in terms.enumerated() where term.canBeEnd {
                if let start = Self.sum(signed[..<at]).flatMap({ UInt64(exactly: $0) }),
                   let end = Self.sum([values[at]] + signed[(at + 1)...]).flatMap({ UInt64(exactly: $0) }), start < end {
                    return .range(start, end)
                }
            }
            return .value(try Self.address(try Self.sum(signed, part.range), part.range))
        case .range(let first, let last):
            let values = try self.values([first, last])
            guard let low = values.first, let high = values.last else { return .empty }
            let start = try Self.address(low, first.range), end = try Self.address(high, last.range)
            return start < end ? .range(start, end) : .endBeforeStart(last.range)
        }
    }

    private static func address(_ value: Int128, _ range: Range<Int>) throws(AddressStop) -> UInt64 {
        guard let address = UInt64(exactly: value) else { throw AddressStop(.outside(range, isBelow: value < 0)) }
        return address
    }

    /// Nil past 128 bits, and never the lowest number they hold.
    static func sum(_ values: some Sequence<Int128>) -> Int128? {
        var result: Int128 = 0
        for value in values {
            let (next, isOver) = result.addingReportingOverflow(value)
            // The lowest number has no opposite: a minus before it would be a trap.
            if isOver || next == .min { return nil }
            result = next
        }
        return result
    }

    private static func sum(_ values: [Int128], _ range: Range<Int>) throws(AddressStop) -> Int128 {
        guard let sum = sum(values) else { throw AddressStop(.outside(range, isBelow: (values.max { $0.magnitude < $1.magnitude } ?? 0) < 0)) }
        return sum
    }

    /// Each is asked, so all that has to be loaded is on its way at once. What is wrong for good is said before what
    /// only takes time.
    private mutating func values(_ parts: [AddressPart]) throws(AddressStop) -> [Int128] {
        var result: [Int128] = [], stop: AddressStop?
        for part in parts {
            do throws(AddressStop) {
                result.append(try value(part))
            } catch {
                if stop == nil || stop?.isLoading == true && !error.isLoading { stop = error }
            }
        }
        if let stop { throw stop }
        return result
    }

    private mutating func value(_ part: AddressPart) throws(AddressStop) -> Int128 {
        switch part.kind {
        case .number(let number, let bare):
            if let bare { note(bare, part.range) }
            guard let number else { throw AddressStop(.outside(part.range, isBelow: false)) }
            return Int128(number)
        case .name(let name): return Int128(try match(name, part.range).value)
        case .register(let name):
            switch names.register(name) {
            case .value(let value): return Int128(value)
            case .notStopped: throw AddressStop(.notStopped(part.range))
            case .none: throw AddressStop(.unknown(part.range, word: "@" + name, near: []))
            }
        case .pointer(let inner, let number):
            let address = try Self.address(try value(inner), inner.range)
            switch names.pointer(at: address) {
            case .value(let value): return Int128(value)
            case .unreadable: throw AddressStop(.unreadable(part.range, bracket: number, at: address))
            case .loading: throw AddressStop(.loading(part.range))
            }
        case .group(let inner): return try value(inner)
        case .sum(let terms):
            let values = try self.values(terms.map(\.part))
            return try Self.sum(zip(terms, values).map { $0.isMinus ? -$1 : $1 }, part.range)
        case .product(let factors):
            var result: Int128 = 1, isOver = false, isBelow = false
            for value in try values(factors) {
                // A zero further on makes all of it zero, however large it was.
                if value == 0 { return 0 }
                isBelow = isBelow != (value < 0)
                if !isOver { (result, isOver) = result.multipliedReportingOverflow(by: value) }
            }
            guard !isOver, result != .min else { throw AddressStop(.outside(part.range, isBelow: isBelow)) }
            return result
        }
    }

    // MARK: Names

    /// A hexadecimal number that is a name too.
    private mutating func note(_ word: String, _ range: Range<Int>) {
        for found in [names.own(word), names.modules(.named(word)), names.symbols(word, in: nil)] {
            guard let match = Self.meant(found.matches, word).first else { continue }
            if let written = AddressText.written(match.name) { taken.append(AddressFix(range: range, text: written)) }
            return
        }
    }

    /// Those written exactly as typed, or all when there is none.
    private static func meant(_ matches: [AddressMatch], _ word: String) -> [AddressMatch] {
        let exact = matches.filter { $0.name == word || $0.kind == .module && $0.name.hasSuffix("/" + word) }
        return exact.isEmpty ? matches : exact
    }

    /// The one that a name means. A register comes first, then an own name, a module, a name of any module, and last the
    /// ways to cut the word at a dot.
    mutating func match(_ name: AddressName, _ range: Range<Int>) throws(AddressStop) -> AddressMatch {
        let piece = name.name, word = piece.text
        var isLoading = false, near: (word: String, library: PlaceLibrary?, range: Range<Int>) = (word, nil, piece.range)
        var found: [AddressMatch] = []
        func take(_ more: AddressFound, _ word: String) {
            found += Self.meant(more.matches, word)
            if more.isLoading { isLoading = true }
        }
        if let owner = name.owner {
            let library = owner.library, modules = names.modules(library)
            take(names.symbols(word, in: library), word)
            if !name.isSymbolOnly {
                take(names.segments(word, of: library), word)
                take(names.elements(word, of: owner.text), word)
            }
            if modules.isLoading { isLoading = true }
            near = modules.matches.isEmpty ? (owner.text, nil, owner.range) : (word, library, piece.range)
        } else {
            var isRunning = false
            if !piece.isQuoted {
                switch names.register(word.lowercased()) {
                case .value(let value): return AddressMatch(kind: .symbol, name: word, value: value)
                case .notStopped: isRunning = true
                case .none: break
                }
            }
            if piece.library == .program {
                take(names.modules(.program), word)
            } else {
                take(names.own(word), word)
                if found.isEmpty { take(names.modules(.named(word)), word) }
            }
            if found.isEmpty { take(names.symbols(word, in: nil), word) }
            if found.isEmpty, !piece.isQuoted {
                let dots = word.unicodeScalars.indices.filter { word.unicodeScalars[$0] == "." }
                for dot in dots.prefix(AddressText.dotLimit) {
                    let left = String(word.unicodeScalars[..<dot]), right = String(word.unicodeScalars[word.unicodeScalars.index(after: dot)...])
                    guard !left.isEmpty, !right.isEmpty else { continue }
                    let library: PlaceLibrary = left == PlaceText.program ? .program : .named(left)
                    let modules = names.modules(library)
                    if modules.isLoading { isLoading = true }
                    if !modules.matches.isEmpty {
                        take(names.symbols(right, in: library), right)
                        take(names.segments(right, of: library), right)
                        near = (right, library, range.lowerBound + left.utf16.count + 1..<range.upperBound)
                    }
                    take(names.elements(right, of: left), right)
                }
            }
            if found.isEmpty, isRunning { throw AddressStop(.notStopped(range)) }
        }
        if isLoading { isSettled = false }
        guard let first = found.first else {
            if isLoading { throw AddressStop(.loading(range)) }
            let fixes = text.unquoted(around: near.range.lowerBound, names).map { [$0] } ?? []
            throw AddressStop(.unknown(near.range, word: near.word, near: Array((fixes + self.near(near.word, near.library, near.range, isSymbolOnly: name.isSymbolOnly))
                .prefix(AddressText.nearLimit))))
        }
        // One place under two names, or found in two ways, is no question.
        guard found.contains(where: { $0.value != first.value }) else { return first }
        let texts = found.prefix(AddressText.rowLimit).map { AddressText.whole($0) }
        let choices = zip(found, texts).map { match, text in
            let isAlone = text != nil && texts.count { $0 == text } == 1
            return AddressChoice(text: isAlone ? text ?? "" : PlaceText.hex(match.value), value: match.value)
        }
        throw AddressStop(.several(range, word: word, choices, count: found.count))
    }

    private func near(_ word: String, _ library: PlaceLibrary?, _ range: Range<Int>, isSymbolOnly: Bool) -> [AddressFix] {
        let typed = Array(word.lowercased().unicodeScalars), allowed = max(1, min(4, (typed.count + 2) / 3))
        var rated: [(rate: Int, text: String)] = []
        guard typed.count <= 80 else { return [] }
        for match in names.similar(to: word, in: library).prefix(AddressText.similarLimit)
            where !(isSymbolOnly && library != nil && match.kind == .segment) {
            let name = match.kind == .module ? PlaceLibraries.lastPart(match.name) : match.name
            let other = Array(name.lowercased().unicodeScalars.prefix(typed.count + allowed + 1))
            var rate = Int.max
            if typed.count > 2, other.starts(with: typed) { rate = 1 }
            if abs(other.count - typed.count) <= allowed { rate = min(rate, Self.distance(typed, other)) }
            let text = library == nil && match.kind == .segment ? AddressText.whole(match) : AddressText.written(match.name)
            if rate <= allowed, let text, !rated.contains(where: { $0.text == text }) { rated.append((rate, text)) }
        }
        return rated.sorted { ($0.rate, $0.text.count, $0.text) < ($1.rate, $1.text.count, $1.text) }
            .prefix(AddressText.nearLimit).map { AddressFix(range: range, text: $0.text) }
    }

    /// Letters to add, drop or change to make one of the other.
    private static func distance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let changed = corner + (x == y ? 0 : 1)
                corner = row[j + 1]
                row[j + 1] = min(changed, row[j] + 1, corner + 1)
            }
        }
        return row.last ?? 0
    }
}
