import Foundation

/// #3409: what may be typed as an address, in every field that takes one.
///
///     range   = address [ ".." address ]          "a-b" too, where both sides are addresses
///     address = term { ("+" | "-") term }         more signs in front of a term: two minus make a plus
///     term    = factor { "*" factor }
///     factor  = hex | 0x hex | #decimal | name | [ address ] | ( address ) | @register
///     name    = [ module ( "!" | "." ) ] symbol | module [ "." segment ] | own name | structure "." element
///
/// Any part of a name can stand in quotes, a quotation mark inside typed twice. `[ ]` reads one pointer.
///
/// This is only the writing: nothing is looked up and nothing can run. `workedOut(with:)` does the rest, as often as names
/// or bytes arrive, without reading the text again. Positions are counted in UTF-16, as text fields do.
public struct AddressText: Equatable, Sendable, PointerMapPrivate {
    /// A line that a person can still look over. A longer one is a pasted file.
    public static let lengthLimit = 1_024
    /// Brackets of both kinds inside each other; pointer paths have about 10. Each costs room on the thread's stack.
    public static let depthLimit = 32
    /// Numbers, names and registers. Each name may cost a search through all names there are.
    public static let partLimit = 64

    public enum Takes: Sendable { case address, range }

    public enum Tree: Equatable, Sendable, PointerMapPrivate {
        case one(AddressPart)
        case range(AddressPart, AddressPart)
    }

    public let text: String
    public let takes: Takes
    /// Nil when nothing is typed, and with a mistake.
    public let tree: Tree?
    public let mistake: AddressMistake?
    /// How much there was to do, for the rows: never more than a few for each letter.
    let steps: Int

    public init(_ text: String, takes: Takes = .address) {
        (self.text, self.takes) = (text, takes)
        let lexer = AddressLexer(text)
        guard lexer.mistake == nil, !lexer.tokens.isEmpty else {
            (tree, mistake, steps) = (nil, lexer.mistake, lexer.steps)
            return
        }
        var parser = AddressParser(lexer.tokens, end: text.utf16.count)
        do throws(AddressMistake) {
            tree = try parser.whole(takes)
            mistake = nil
        } catch {
            (tree, mistake) = (nil, error)
        }
        steps = lexer.steps + parser.steps
    }

    public var isEmpty: Bool { tree == nil && mistake == nil }
}

/// A part of the text that has a value, and where it stands.
public struct AddressPart: Equatable, Sendable, PointerMapPrivate {
    public indirect enum Kind: Equatable, Sendable, PointerMapPrivate {
        /// Nil: more than 64 bits. `bare`: the word as typed when it is hexadecimal without a mark, so it could be a name.
        case number(UInt64?, bare: String?)
        case name(AddressName)
        /// Small letters, without "@".
        case register(String)
        /// Counted from 1 by where the bracket opens.
        case pointer(AddressPart, number: Int)
        case group(AddressPart)
        case sum([AddressTerm])
        case product([AddressPart])
    }

    public let kind: Kind
    public let range: Range<Int>
}

public struct AddressTerm: Equatable, Sendable, PointerMapPrivate {
    public let part: AddressPart
    /// With all signs in front of it counted.
    public let isMinus: Bool
    /// One minus and no other sign stands between it and the term before, so it can also mean "up to".
    public let canBeEnd: Bool
}

public struct AddressName: Equatable, Sendable, PointerMapPrivate {
    public struct Piece: Equatable, Sendable, PointerMapPrivate {
        public let text: String
        public let isQuoted: Bool
        public let range: Range<Int>

        /// `program` without quotes is the program itself.
        var library: PlaceLibrary { !isQuoted && text == PlaceText.program ? .program : .named(text) }
    }

    /// What stands before "!", or before a "." beside quotes. The dots of a word without quotes are left for later: only
    /// the names tell which of them ends the module.
    public let owner: Piece?
    /// The two are joined by "!", so a segment cannot be meant.
    public let isSymbolOnly: Bool
    public let name: Piece
}

/// A mistake in the writing.
public struct AddressMistake: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case tooLong(limit: Int)
        case tooDeep(limit: Int)
        case tooManyParts(limit: Int)
        /// A sign that is not seen: it turns the direction of writing, or has no width. Refused and not dropped, since the
        /// text looks like another one than it is. Line ends and tabs count as blanks, as pasted lines end with them, but
        /// not inside quotes.
        case hiddenSign
        case openQuote
        case emptyQuotes
        /// A number or a name is missing, at the end or between two signs.
        case valueMissing
        /// A plus with nothing before it.
        case plusFirst
        case openBracket
        /// Closes nothing, or a bracket of the other kind.
        case strayBracket
        case signMissing
        case unfinishedNumber
        case notDecimal
        case noSuchSign
        case rangeNotHere
        case registerMissing
        /// Beside "!", or behind a "." that follows quotes.
        case nameMissing
    }

    public let reason: Reason
    /// Empty where something is missing.
    public let range: Range<Int>
}
