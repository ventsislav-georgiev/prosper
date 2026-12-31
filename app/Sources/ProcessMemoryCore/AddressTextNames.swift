import Foundation

/// Something with a name and a value, as whoever knows the names hands it over.
public struct AddressMatch: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: Int, Sendable { case own, module, segment, element, symbol }

    public let kind: Kind
    /// As it is written, not as it was typed. Of a module, with as many folders as tell it from others.
    public let name: String
    /// The module it belongs to, or that it is.
    public let library: PlaceLibrary?
    /// Of an element, the structure it belongs to.
    public let structure: String?
    /// The address; of an element, its offset.
    public let value: UInt64

    public init(kind: Kind, name: String, library: PlaceLibrary? = nil, structure: String? = nil, value: UInt64) {
        (self.kind, self.name, self.library, self.structure, self.value) = (kind, name, library, structure, value)
    }
}

/// What is known of a name so far.
public struct AddressFound: Equatable, Sendable, PointerMapPrivate {
    public let matches: [AddressMatch]
    /// More can still come.
    public let isLoading: Bool

    public init(_ matches: [AddressMatch], isLoading: Bool = false) { (self.matches, self.isLoading) = (matches, isLoading) }

    public static let none = AddressFound([])
    public static let loading = AddressFound([], isLoading: true)
}

public enum AddressPointer: Equatable, Sendable {
    case value(UInt64)
    case unreadable
    case loading
}

public enum AddressRegister: Equatable, Sendable {
    case value(UInt64)
    /// There is no register of this name.
    case none
    /// There is one, but the program runs.
    case notStopped
}

/// Whoever knows the names, the memory and the registers. No call may wait: what is not there yet is "loading", and the
/// same text is worked out again when it has come.
///
/// Names are asked for in any case of letters. All that differ only in that may be handed over: the one written exactly as
/// typed is then taken.
public protocol AddressNames {
    func own(_ name: String) -> AddressFound
    /// `.named` can have folders in front, as in "Tools/libfoo.dylib".
    func modules(_ library: PlaceLibrary) -> AddressFound
    /// In every module when `library` is nil.
    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound
    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound
    func elements(_ name: String, of structure: String) -> AddressFound
    /// Small letters.
    func register(_ name: String) -> AddressRegister
    /// The 8 bytes there, without signature bits.
    func pointer(at address: UInt64) -> AddressPointer
    /// Names that could be meant by a word nothing is called by; in any order, the first `AddressText.similarLimit` are
    /// looked at.
    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch]
    /// Names that hold what is typed so far, in any order; the first `AddressText.candidateLimit` are looked at. With a
    /// library, only what it has: its segments and symbols.
    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch]
    /// The longest name with signs or blanks in it that the text begins with. It was then typed without its quotes.
    func beginning(of text: String) -> String?
}

public extension AddressNames {
    func elements(_ name: String, of structure: String) -> AddressFound { .none }
    func register(_ name: String) -> AddressRegister { .none }
    func beginning(of text: String) -> String? { nil }
}
