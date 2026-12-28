import Foundation

/// Why a typed address was not taken.
public struct PlaceRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Reason: Equatable, Sendable {
        case empty
        case tooLong(limit: Int)
        case tooManyTerms(limit: Int)
        /// It ends with a sign, "0x" or "#".
        case unfinished
        case openQuote
        case unknownName
        case severalLibraries
        /// A name after a sign.
        case nameNotFirst
        /// Multiplication, division and brackets.
        case notHere
        case signMissing
        case notANumber
        case notDecimal
        case pastEnd
        /// "+10" at a row that lies below no other.
        case noParent
    }

    public let reason: Reason
    /// The wrong part, counted in UTF-16 as text fields do. Empty where something is missing.
    public let range: Range<Int>
    /// What to put there instead, ready to be typed. Private like any name.
    public let suggestion: String?

    /// Without the suggestion: this may end in a log.
    public var description: String { "\(reason) at \(range)" }
}

public struct PlaceRead: Equatable, Sendable {
    public let place: KeptPlace
    /// The typed word is a number (or the word for the program) and the name of a library too, and was not taken as
    /// the name: this text, with quotes, gives the library.
    public let quoted: String?
}

/// Reads a typed address: `[start] {("+" | "-") number}`, blanks anywhere between the parts.
///
/// The start is a number, `program`, or the name of a library; without one the address counts from the row above. The
/// first number after it is the offset; all further ones together are the one more distance of `KeptPlace`.
/// Numbers are hexadecimal, with or without 0x; "#4096" is decimal.
public struct PlaceReader: Sendable {
    public static let lengthLimit = 8_192
    public static let termLimit = 16

    private enum Part {
        case sign(isMinus: Bool)
        case word(String, isQuoted: Bool)
    }

    private let libraries: PlaceLibraries?
    private let known: Set<PlaceLibrary>
    private let hasParent: Bool

    /// `known`: libraries that are taken under exactly this text though they are not loaded: those of the row whose
    /// address is typed, or its own text could not be typed back.
    public init(libraries: PlaceLibraries?, known: Set<PlaceLibrary> = [], hasParent: Bool = true) {
        (self.libraries, self.known, self.hasParent) = (libraries, known, hasParent)
    }

    public func read(_ text: String) throws(PlaceRefusal) -> PlaceRead {
        do throws(PlaceRefusal) { return try readParts(text) } catch { throw withQuotes(error, text) }
    }

    /// "My Game+10" and "foo-bar.dylib" stop at a blank or a sign: when the text begins with such a name and stopped
    /// inside of it, the name in quotes is what was meant.
    private func withQuotes(_ refusal: PlaceRefusal, _ text: String) -> PlaceRefusal {
        switch refusal.reason {
        case .unknownName, .signMissing, .notHere, .notANumber, .nameNotFirst: break
        default: return refusal
        }
        let rest = text.unicodeScalars.drop { $0.properties.isWhitespace }
        let from = text.utf16.count - rest.reduce(0) { $0 + UTF16.width($1) }
        guard let name = libraries?.beginning(of: String(rest)), refusal.range.lowerBound < from + name.utf16.count,
              (try? libraries?.library(typed: name)) != nil else { return refusal }
        return PlaceRefusal(reason: refusal.reason, range: from..<from + name.utf16.count,
                            suggestion: PlaceText.written(name))
    }

    private func readParts(_ text: String) throws(PlaceRefusal) -> PlaceRead {
        let parts = try self.parts(text)
        var base: KeptPlace.Base = .parent, quoted: String?, numbers: [(Int128, Range<Int>)] = []
        var isMinus: Bool?, hasStart = false
        for (part, range) in parts {
            switch part {
            case .sign(let minus):
                guard isMinus == nil else { throw refusal(.notANumber, range) }
                isMinus = minus
            case .word(let word, let isQuoted):
                if let minus = isMinus {
                    guard numbers.count < Self.termLimit else {
                        throw refusal(.tooManyTerms(limit: Self.termLimit), range)
                    }
                    let number = Int128(try self.number(word, isQuoted, range))
                    numbers.append((minus ? -number : number, range))
                    isMinus = nil
                } else if hasStart || !numbers.isEmpty {
                    throw refusal(.signMissing, range.lowerBound..<range.lowerBound)
                } else {
                    (base, quoted) = try start(word, isQuoted, range)
                    hasStart = true
                }
            }
        }
        let end = text.utf16.count
        guard isMinus == nil else { throw refusal(.unfinished, end..<end) }
        guard hasStart || !numbers.isEmpty else { throw refusal(.empty, 0..<end) }
        let whole = (parts.first?.1.lowerBound ?? 0)..<(parts.last?.1.upperBound ?? end)
        guard hasStart || hasParent else { throw refusal(.noParent, whole) }
        guard let place = Self.place(base, numbers.map(\.0)) else { throw refusal(.pastEnd, whole) }
        return PlaceRead(place: place, quoted: quoted)
    }

    /// How far to shift: "10", "+10", "-10+4", "#16".
    public static func distance(_ text: String) throws(PlaceRefusal) -> PlaceDistance {
        let place = try PlaceReader(libraries: nil).read(text).place
        let whole = 0..<text.utf16.count
        var sum = place.offset.value + place.added.value
        switch place.base {
        case .number(let number): sum += Int128(number)
        case .parent: break
        case .library: throw PlaceRefusal(reason: .notANumber, range: whole, suggestion: nil)
        }
        guard let distance = PlaceDistance(exactly: sum) else {
            throw PlaceRefusal(reason: .pastEnd, range: whole, suggestion: nil)
        }
        return distance
    }

    // MARK: Parts

    /// The text cut at signs and blanks, and where each part is.
    private func parts(_ text: String) throws(PlaceRefusal) -> [(Part, Range<Int>)] {
        let scalars = Array(text.unicodeScalars.prefix(Self.lengthLimit + 1))
        guard scalars.count <= Self.lengthLimit else {
            throw refusal(.tooLong(limit: Self.lengthLimit), 0..<text.utf16.count)
        }
        var places = [0]
        for scalar in scalars { places.append((places.last ?? 0) + UTF16.width(scalar)) }
        func string(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(scalars[range])) }
        func sign(_ scalar: Unicode.Scalar) -> Bool? {
            scalar == "+" ? false : scalar == "-" || scalar == "\u{2212}" ? true : nil
        }
        func isForeign(_ scalar: Unicode.Scalar) -> Bool { "*\u{D7}\u{F7}[](){}".unicodeScalars.contains(scalar) }

        var result: [(Part, Range<Int>)] = [], at = 0
        while at < scalars.count {
            let from = at, scalar = scalars[at]
            func add(_ part: Part) { result.append((part, places[from]..<places[at])) }
            if scalar.properties.isWhitespace {
                at += 1
            } else if let isMinus = sign(scalar) {
                at += 1
                add(.sign(isMinus: isMinus))
            } else if scalar == "\"" {
                var name = String.UnicodeScalarView(), isClosed = false
                at += 1
                while at < scalars.count, !isClosed {
                    if scalars[at] != "\"" {
                        name.append(scalars[at])
                    } else if at + 1 < scalars.count, scalars[at + 1] == "\"" {
                        name.append("\"")
                        at += 1
                    } else {
                        isClosed = true
                    }
                    at += 1
                }
                guard isClosed else { throw refusal(.openQuote, places[from]..<places[at]) }
                add(.word(String(name), isQuoted: true))
            } else {
                while at < scalars.count, !scalars[at].properties.isWhitespace, sign(scalars[at]) == nil,
                      scalars[at] != "\"", !isForeign(scalars[at]) { at += 1 }
                guard at > from else { throw refusal(.notHere, places[from]..<places[from + 1]) }
                add(.word(string(from..<at), isQuoted: false))
            }
        }
        return result
    }

    private func refusal(_ reason: PlaceRefusal.Reason, _ range: Range<Int>) -> PlaceRefusal {
        PlaceRefusal(reason: reason, range: range, suggestion: nil)
    }

    // MARK: Words

    private func start(_ word: String, _ isQuoted: Bool, _ range: Range<Int>) throws(PlaceRefusal) -> (KeptPlace.Base, String?) {
        if !isQuoted {
            let other = libraries?.hasLibrary(typed: word) == true ? PlaceText.written(word) : nil
            switch PlaceWord(word) {
            case .number(let number): return (.number(number), other)
            case .program: return (.library(.program), other)
            case .tooLarge: throw refusal(.pastEnd, range)
            case .unfinished: throw refusal(.unfinished, range)
            case .notDecimal: throw refusal(.notDecimal, range)
            case .name: break
            }
        }
        if known.contains(.named(word)) { return (.library(.named(word)), nil) }
        do throws(PlaceFault) {
            if let library = try libraries?.library(typed: word) { return (.library(library), nil) }
        } catch {
            throw refusal(.severalLibraries, range)
        }
        // "10/2", but not a path.
        if !isQuoted, word.contains("/"), word.split(separator: "/").allSatisfy({ PlaceWord(String($0)).isNumber }) {
            throw refusal(.notHere, range)
        }
        throw PlaceRefusal(reason: .unknownName, range: range, suggestion: libraries?.nearest(to: word))
    }

    private func number(_ word: String, _ isQuoted: Bool, _ range: Range<Int>) throws(PlaceRefusal) -> UInt64 {
        if !isQuoted {
            switch PlaceWord(word) {
            case .number(let number): return number
            case .tooLarge: throw refusal(.pastEnd, range)
            case .unfinished: throw refusal(.unfinished, range)
            case .notDecimal: throw refusal(.notDecimal, range)
            case .program: throw refusal(.nameNotFirst, range)
            case .name: break
            }
            if word.contains("/"), word.split(separator: "/").allSatisfy({ PlaceWord(String($0)).isNumber }) {
                throw refusal(.notHere, range)
            }
        }
        let isName = isQuoted || libraries?.hasLibrary(typed: word) == true
        throw refusal(isName ? .nameNotFirst : .notANumber, range)
    }

    /// Nil past the end.
    private static func place(_ base: KeptPlace.Base, _ numbers: [Int128]) -> KeptPlace? {
        // At most `termLimit` numbers of 64 bits: the sum cannot run over.
        guard let offset = PlaceDistance(exactly: numbers.first ?? 0),
              let added = PlaceDistance(exactly: numbers.dropFirst().reduce(0, +)) else { return nil }
        switch base {
        case .number(let number): return .number(number, offset, added: added)
        case .library(let library): return .library(library, offset, added: added)
        case .parent: return .afterParent(offset, added: added)
        }
    }
}

private extension PlaceWord {
    var isNumber: Bool { if case .number = self { true } else { false } }
}
