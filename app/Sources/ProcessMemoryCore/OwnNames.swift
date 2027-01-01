import Foundation

/// Lasting, as `KeptID`: a lower number was made earlier.
public struct OwnNameID: Hashable, Comparable, Sendable {
    let number: UInt64

    public static func < (a: OwnNameID, b: OwnNameID) -> Bool { a.number < b.number }
}

/// One run of a program. The start tells it from a later one that got the same number.
public struct OwnNameRun: Hashable, Sendable {
    public let pid: Int32
    public let start: UInt64

    public init(pid: Int32, start: UInt64) { (self.pid, self.start) = (pid, start) }
}

/// Where a name stands.
public enum OwnNamePlace: Hashable, Sendable, PointerMapPrivate {
    /// "Fixed place". The build id tells this file from another version of it.
    case fixed(PlaceLibrary, build: UUID, offset: PlaceDistance)
    /// An address text. `builds`: of the libraries it went through when it was made; one more than these means another version.
    /// `run`: only when nothing but numbers leads to it, which mean something else in another run; not in a file.
    case workedOut(String, builds: Set<UUID>, run: OwnNameRun?)
    case thisRun(UInt64, OwnNameRun)

    public enum Mark: CaseIterable, Sendable { case fixed, workedOut, thisRun }

    public var mark: Mark {
        switch self {
        case .fixed: .fixed
        case .workedOut: .workedOut
        case .thisRun: .thisRun
        }
    }

    /// The same place, however much of the folders its text says, and whenever it was checked.
    func isSame(as other: OwnNamePlace) -> Bool {
        switch (self, other) {
        case (.fixed(let a, let build, let offset), .fixed(let b, let otherBuild, let otherOffset)):
            build == otherBuild && KeptPlace.library(a, offset).withoutHome == KeptPlace.library(b, otherOffset).withoutHome
        case (.workedOut(let a, _, _), .workedOut(let b, _, _)): a == b || OwnNamesPart.withoutHome(a, []) == OwnNamesPart.withoutHome(b, [])
        default: self == other
        }
    }
}

/// #3427: a name that a person gave to a place.
public struct OwnName: Equatable, Sendable, PointerMapPrivate {
    /// #3504: empty: only a note stands there, and no address text can lead to it.
    public internal(set) var name: String
    /// Can have lines. For drawing take `OwnNamesWords.note`.
    public internal(set) var note: String
    public internal(set) var color: KeptColor?
    public internal(set) var place: OwnNamePlace
    /// What its file said that this version does not know.
    var extra = KeptExtra()

    init(_ name: String, _ place: OwnNamePlace, note: String = "", color: KeptColor? = nil) {
        (self.name, self.place, self.note, self.color) = (name, place, note, color)
    }

    public static func isBlank(_ text: String) -> Bool { text.unicodeScalars.allSatisfy(\.properties.isWhitespace) }
}

/// Why something was not done. Then nothing at all was.
public enum OwnNameRefusal: Error, Equatable, Sendable, PointerMapPrivate {
    case empty
    case tooLong(limit: Int)
    /// A sign that is not seen, or that turns the direction of writing.
    case hiddenSign
    case register
    /// Another one is called so, large and small letters being the same.
    case taken
    case noteTooLong(limit: Int)
    case tooMany(limit: Int)
    case nothingChosen
    case noSuchName
    /// None of the chosen ones is of another version.
    case nothingToConfirm
    case noProgram
    /// What there is to say of the typed address.
    case address(AddressOutcome)
    /// The address needs this name, which has no address now.
    case needs(String)
    /// It would name itself, also over others.
    case circle
    case tooDeep(limit: Int)
    /// Another address text has this name in it and would get too long.
    case textTooLong(limit: Int)
    /// The names have changed since the question was made.
    case outdated
    /// #3529: the address was meant for the program that was open before.
    case otherProgram
}

/// #3427: the one rule for what a name may be. Asked while a person types, and of each name in a file.
public struct OwnNameRule: Equatable, Sendable, PointerMapPrivate {
    /// Characters as Unicode counts them.
    public static let lengthLimit = 200
    public static let noteLimit = 10_000

    /// Without the blanks around it.
    public let name: String
    /// As it has to be typed: in quotes when it holds signs or blanks, or would be read as something else.
    public let written: String
    /// Without quotes it is a number: say so, and show `written`.
    public let readsAsNumber: Bool

    public var needsQuotes: Bool { written != name }

    public init(_ text: String) throws(OwnNameRefusal) {
        let scalars = text.unicodeScalars
        let start = scalars.firstIndex { !$0.properties.isWhitespace } ?? scalars.endIndex
        let end = scalars.lastIndex { !$0.properties.isWhitespace }.map { scalars.index(after: $0) } ?? start
        let name = String(scalars[start..<end])
        guard name.unicodeScalars.count <= Self.lengthLimit else { throw .tooLong(limit: Self.lengthLimit) }
        guard !name.isEmpty else { throw .empty }
        guard !name.unicodeScalars.contains(where: Self.isRefused) else { throw .hiddenSign }
        // U+2800 is a letter of Braille without a dot.
        guard Self.key(name).unicodeScalars.contains(where: { $0 != " " && $0 != "\u{2800}" }) else { throw .empty }
        guard !(AddressText.couldBeRegister(name) && name.utf8.allSatisfy { PlaceWord.isDigit(Unicode.Scalar($0), 36) }) else {
            throw .register
        }
        guard let written = AddressText.written(name) else { throw .hiddenSign }
        (self.name, self.written) = (name, written)
        readsAsNumber = switch PlaceWord(name) {
        case .number, .tooLarge: true
        default: false
        }
    }

    /// Those that join letters, or choose between two pictures of one, are part of real words and pictures.
    private static func isRefused(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\u{200C}" || scalar == "\u{200D}" || (0xFE00...0xFE0F).contains(scalar.value) { return false }
        return AddressLexer.isHidden(scalar) || scalar.properties.isDefaultIgnorableCodePoint
    }

    /// Two names with the same key are the same name: large and small letters, one sign or a letter and its mark, blanks of any
    /// kind, and joining signs make no difference.
    static func key(_ name: String) -> String {
        if name.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) { return name.lowercased() }
        var result = String.UnicodeScalarView()
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars where !scalar.properties.isDefaultIgnorableCodePoint {
            result.append(scalar.properties.isWhitespace ? " " : scalar)
        }
        return String(result).lowercased()
    }
}

/// The names inside an address text that can be own ones.
struct OwnNameUses: PointerMapPrivate {
    private(set) var all: [(key: String, range: Range<Int>)] = []
    private(set) var hasPointer = false
    /// False: nothing but numbers lead there, and they mean something for one run only. By the writing, not by what is asked for: a
    /// number can be the name of a library too.
    private(set) var hasName = false

    init(_ text: AddressText) {
        if case .one(let part)? = text.tree { look(part) }
    }

    var keys: Set<String> { Set(all.map(\.key)) }

    /// No deeper than `AddressText.depthLimit`.
    private mutating func look(_ part: AddressPart) {
        switch part.kind {
        case .name(let name):
            hasName = true
            guard name.owner == nil, !name.isSymbolOnly, name.name.library != .program else { return }
            all.append((OwnNameRule.key(name.name.text), name.name.range))
        case .pointer(let inner, _):
            hasPointer = true
            look(inner)
        case .group(let inner): look(inner)
        case .sum(let terms): for term in terms { look(term.part) }
        case .product(let factors): for factor in factors { look(factor) }
        case .register: hasName = true
        case .number: break
        }
    }

    /// The text with other names in place of these. By key: how the new one is typed.
    static func renamed(_ text: String, _ new: [String: String]) -> String {
        var units = Array(text.utf16)
        for use in OwnNameUses(AddressText(text)).all.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            if let name = new[use.key], use.range.upperBound <= units.count { units.replaceSubrange(use.range, with: Array(name.utf16)) }
        }
        return String(decoding: units, as: UTF16.self)
    }
}
