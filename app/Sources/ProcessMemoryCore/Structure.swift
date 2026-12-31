import Foundation

/// Lasting: a number of one list is never given to a second structure, also not after a delete and its undo.
public struct StructureID: Hashable, Sendable {
    let number: UInt64
}

/// Lasting like the number of a structure, and higher than that of every field made before.
public struct StructureFieldID: Hashable, Sendable {
    let number: UInt64
}

/// Where a pointer leads.
public struct StructureLink: Hashable, Sendable {
    public var structure: StructureID
    /// The pointer shows this far into the structure, not at its start.
    public var into: Int64

    public init(_ structure: StructureID, into: Int64 = 0) { (self.structure, self.into) = (structure, into) }
}

public enum StructureType: Hashable, Sendable {
    case value(ValueType)
    /// Nil: nothing is known about what lies there.
    case pointer(StructureLink?)
    /// All three lengths are in bytes.
    case text(Int)
    /// Two bytes for each sign.
    case wideText(Int)
    case bytes(Int)
    /// Another structure lies here itself, not a pointer to it.
    case inner(StructureID)

    static let pointerSize = 8

    /// The structure it leads to or holds.
    public var structure: StructureID? {
        switch self {
        case .pointer(let link): link?.structure
        case .inner(let structure): structure
        case .value, .text, .wideText, .bytes: nil
        }
    }

    /// Bytes to read for it. An inner structure has none of its own: its fields are read.
    public var size: Int {
        switch self {
        case .value(let kind): kind.size
        case .pointer: Self.pointerSize
        case .text(let length), .wideText(let length), .bytes(let length): length
        case .inner: 0
        }
    }
}

/// What a person gives a field.
public struct StructureField: Equatable, Sendable {
    /// From the start of the structure; may be below zero.
    public var offset: Int64
    /// May be empty.
    public var name: String
    public var type: StructureType
    public var show: KeptShow
    public var color: KeptColor?

    public init(offset: Int64, name: String = "", type: StructureType, show: KeptShow = .usual, color: KeptColor? = nil) {
        (self.offset, self.name, self.type, self.show, self.color) = (offset, name, type, show, color)
    }
}

/// What was touched in a dialog for one or many fields. The rest stays as it is in each of them.
public struct StructureEdit: Equatable, Sendable {
    public enum Color: Equatable, Sendable { case clear, set(KeptColor) }

    /// For one field only.
    public var offset: Int64?
    public var name: String?
    public var type: StructureType?
    public var show: KeptShow?
    public var color: Color?

    public init(offset: Int64? = nil, name: String? = nil, type: StructureType? = nil, show: KeptShow? = nil, color: Color? = nil) {
        (self.offset, self.name, self.type, self.show, self.color) = (offset, name, type, show, color)
    }

    func apply(to field: inout StructureField) {
        if let offset { field.offset = offset }
        if let name { field.name = name }
        if let type { field.type = type }
        if let show { field.show = show }
        switch color {
        case nil: break
        case .clear?: field.color = nil
        case .set(let new)?: field.color = new
        }
    }
}

/// Bytes between fields that belong to none.
public struct StructureGap: Equatable, Sendable {
    public let offset: Int64
    /// Can be longer than any one field.
    public let size: UInt64
}

public struct StructureLimits: Equatable, Sendable {
    /// Of one structure.
    public var fields = 10_000
    public var allFields = 100_000
    /// Shared and local ones.
    public var structures = 1_000
    /// Structures lying inside each other; one without an inner structure is the first.
    public var depth = 16
    /// Rows opened one below the other. Pointers can lead on without an end.
    public var levels = 256
    /// Signs of a name.
    public var name = 200
    /// Bytes of one text or byte field.
    public var length = 65_536
    public var steps = 100

    public init() {}
}

/// Why an act did not happen. Nothing has changed.
public enum StructureRefusal: Error, Equatable, Sendable {
    case nothingChosen
    case noSuchStructure
    case noSuchField
    case tooManyFields(limit: Int)
    case tooManyFieldsInAll(limit: Int)
    case tooManyStructures(limit: Int)
    case tooDeep(limit: Int)
    case tooFarOpen(limit: Int)
    case nameTooLong(limit: Int)
    case nameMissing
    /// 1 to the limit.
    case length(limit: Int)
    /// Signs of two bytes in an odd number of bytes.
    case oddLength
    /// The field, or one of a structure inside it, would lie outside of what an offset can say.
    case outside
    case offsetForMany
    case holdsItself
    /// A local structure belongs to one field.
    case localElsewhere
    case sharedAlready
    case localHasNoName
    case noGaps
    /// Gaps are filled with values, pointers without a link, text or bytes.
    case noFilling
    /// Rows of the list of values cannot follow a pointer, and where this one leads is not known.
    case pointerNotRead
    case noAddress
}

public struct StructureAct: Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable {
        case addFields, changeFields, deleteFields, moveOffsets, fillGaps
        case addStructures, addLocal, share, rename, deleteStructure
    }

    public let kind: Kind
    /// Fields; for `addStructures` structures; else 1.
    public let count: Int
}
