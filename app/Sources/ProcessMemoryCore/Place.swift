import Foundation

/// How far from one address to another, either way. No longer than all addresses together, so sums of a few never
/// run over in 128 bits.
public struct PlaceDistance: Hashable, Sendable {
    public static let zero = PlaceDistance(0)
    static let limit = Int128(UInt64.max)

    let value: Int128

    public init(_ value: Int64) { self.value = Int128(value) }

    public init?(exactly value: Int128) {
        guard (-Self.limit...Self.limit).contains(value) else { return nil }
        self.value = value
    }

    func adding(_ other: PlaceDistance) -> PlaceDistance? { PlaceDistance(exactly: value + other.value) }
}

/// Where a row's value lies: a base, an offset, and one more distance that the text keeps apart ("game+1A20+8").
/// The steps of a pointer row stand beside it, in `KeptData`.
public struct KeptPlace: Hashable, Sendable {
    public enum Base: Hashable, Sendable {
        case number(UInt64)
        case library(PlaceLibrary)
        /// The address of the row above.
        case parent
    }

    public let base: Base
    public let offset: PlaceDistance
    public let added: PlaceDistance

    private init(_ base: Base, _ offset: PlaceDistance, _ added: PlaceDistance) {
        (self.base, self.offset, self.added) = (base, offset, added)
    }

    public static func address(_ address: UInt64) -> KeptPlace { KeptPlace(.number(address), .zero, .zero) }

    /// Nil when the sum is no address, so a number always is one.
    public static func number(_ number: UInt64, _ offset: PlaceDistance, added: PlaceDistance = .zero) -> KeptPlace? {
        let place = KeptPlace(.number(number), offset, added)
        guard case .at = place.workedOut(from: number) else { return nil }
        return place
    }

    public static func library(_ library: PlaceLibrary, _ offset: PlaceDistance, added: PlaceDistance = .zero) -> KeptPlace {
        KeptPlace(.library(library), offset, added)
    }

    public static func afterParent(_ offset: PlaceDistance, added: PlaceDistance = .zero) -> KeptPlace {
        KeptPlace(.parent, offset, added)
    }

    /// `parent`: what the row above was worked out to; nil when there is none or it is a group.
    public func workedOut(in libraries: PlaceLibraries?, parent: PlaceState?) -> PlaceState {
        switch base {
        case .number(let number): return workedOut(from: number)
        case .library(let library):
            guard let libraries else { return .nowhere(.notLoaded) }
            do { return workedOut(from: try libraries.start(of: library)) } catch { return .nowhere(error) }
        case .parent:
            if parent == .nowhere(.notFollowed) { return .nowhere(.notFollowed) }
            guard case .at(let address)? = parent else { return .nowhere(.noParentAddress) }
            return workedOut(from: address)
        }
    }

    func workedOut(from start: UInt64) -> PlaceState {
        UInt64(exactly: Int128(start) + offset.value + added.value).map { .at($0) } ?? .nowhere(.pastEnd)
    }

    /// The same place, so much further on. Nil when that leaves the address space.
    func shifted(by distance: PlaceDistance) -> KeptPlace? {
        if case .number(let number) = base {
            return UInt64(exactly: Int128(number) + distance.value).flatMap { .number($0, offset, added: added) }
        }
        return offset.adding(distance).map { KeptPlace(base, $0, added) }
    }
}

/// Places as text. What `whole` gives can be typed back and gives the same place.
public enum PlaceText {
    /// The word for the program itself. A library of this name is written in quotes.
    static let program = "program"

    public static func whole(_ place: KeptPlace) -> String { text(place, name: written) }

    /// For a narrow column: folders and the middle of a long name are left out, and "…" says so. Never reads as another
    /// place: a text with "…" is refused when it is typed. The name is another program's: signs that cannot be seen are left out.
    public static func short(_ place: KeptPlace) -> String {
        text(place) { name in
            let own = PlaceLibraries.lastPart(name), clean = ScanWords.shown(own, max: .max), last = clean == own ? own : clean + "…"
            let cut = last.count > 28 ? last.prefix(14) + "…" + last.suffix(13) : last[...]
            let folder = last.unicodeScalars.count < name.unicodeScalars.count ? "…/" : ""
            return folder + (cut.count < last.count || clean != own ? String(cut) : written(last))
        }
    }

    private static func text(_ place: KeptPlace, name: (String) -> String) -> String {
        var result = switch place.base {
        case .number(let number): hex(number)
        case .library(.program): program
        case .library(.named(let library)): name(library)
        case .parent: ""
        }
        if place.offset != .zero || place.added != .zero || place.base == .parent { result += signed(place.offset) }
        if place.added != .zero { result += signed(place.added) }
        return result
    }

    /// Capital letters, nothing before them, no marks between them.
    public static func hex(_ address: UInt64) -> String { String(address, radix: 16, uppercase: true) }

    static func signed(_ distance: PlaceDistance) -> String {
        (distance.value < 0 ? "-" : "+") + String(distance.value.magnitude, radix: 16, uppercase: true)
    }

    /// A name as it has to be typed. A quotation mark inside is typed twice.
    static func written(_ name: String) -> String {
        guard !isPlain(name) else { return name }
        var result = "\""
        for scalar in name.unicodeScalars {
            result.unicodeScalars.append(scalar)
            if scalar == "\"" { result.unicodeScalars.append(scalar) }
        }
        result.unicodeScalars.append("\"")
        return result
    }

    /// Whether the name needs no quotes.
    static func isPlain(_ name: String) -> Bool {
        PlaceWord(name) == .name && name.unicodeScalars.allSatisfy {
            $0.isASCII ? "._/".unicodeScalars.contains($0) || PlaceWord.isDigit($0, 36) : $0.properties.isAlphabetic
        }
    }
}

/// What a word without quotes is.
enum PlaceWord: Equatable {
    case number(UInt64)
    case tooLarge
    case unfinished
    /// "#" and then something else than decimal digits.
    case notDecimal
    case program
    case name

    init(_ word: String) {
        let scalars = Array(word.unicodeScalars)
        let isDecimal = scalars.first == "#"
        let hasMark = scalars.count > 1 && scalars.first == "0" && (scalars[1] == "x" || scalars[1] == "X")
        let digits = scalars.dropFirst(isDecimal ? 1 : hasMark ? 2 : 0), radix = isDecimal ? 10 : 16
        if digits.isEmpty {
            self = .unfinished
        } else if digits.allSatisfy({ Self.isDigit($0, radix) }) {
            self = UInt64(String(String.UnicodeScalarView(digits)), radix: radix).map { .number($0) } ?? .tooLarge
        } else {
            self = isDecimal ? .notDecimal : word == PlaceText.program ? .program : .name
        }
    }

    static func isDigit(_ scalar: Unicode.Scalar, _ radix: Int) -> Bool {
        scalar.isASCII && Character(scalar).isLetterOrDigit(below: radix)
    }
}

private extension Character {
    func isLetterOrDigit(below radix: Int) -> Bool { Int(String(self), radix: radix) != nil }
}
