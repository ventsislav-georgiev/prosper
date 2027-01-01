import Foundation

public enum ObjectLanguage: CaseIterable, Sendable { case objectiveC, swift, cxx }

/// #3541: what kind of object lies at an address. Its texts are a stranger's, already made fit for drawing.
public struct ObjectKind: Equatable, Sendable, PointerMapPrivate {
    public enum Source: CaseIterable, Sendable {
        /// The record of its class was read and fits in every step.
        case record
        /// Only its first word is known: it is exactly the address of a name in a loaded file.
        case name
    }

    public let name: String
    public let language: ObjectLanguage
    /// Of each object of this class; nil when the class does not say. One object can have more behind it.
    public let size: Int?
    /// The class above it. Nil: there is none, there are several, or it is not known.
    public let above: String?
    public let source: Source
    /// The address is that of an inner part, so many bytes behind the start of the object.
    public let inside: Int?

    init(name: String, language: ObjectLanguage, size: Int? = nil, above: String? = nil, source: Source, inside: Int? = nil) {
        (self.name, self.language, self.size) = (name, language, size)
        (self.above, self.source, self.inside) = (above, source, inside)
    }
}

public enum ObjectAnswer: Equatable, Sendable, PointerMapPrivate {
    case object(ObjectKind)
    /// The pointer itself is the object, a number or a short text: it leads nowhere.
    case small
}

public enum ObjectKindWords {
    /// What stands beside a pointer.
    public static func text(_ answer: ObjectAnswer) -> String {
        switch answer {
        case .small: "small object"
        case .object(let kind): (kind.inside == nil ? "" : "inside ") + kind.name + (kind.language == .cxx ? " (C++)" : "")
        }
    }
}

/// How far one search goes. No number of the other program can lift one of these.
enum ObjectKindLimit {
    static let addresses = 512
    /// Classes one above the other, and letters of one name.
    static let above = 64, name = 1_024
    /// Of one object. What says more is no class.
    static let size: UInt64 = 1 << 28
    /// Blocks read by one search. A usual class takes about 10 and shares those above it with others, so 512 objects of as many
    /// classes stay below 10,000. One address alone can ask for about 1,700 at most, in a made-up chain. This many blocks are
    /// 4 MB, which is also all that a search holds.
    static let readings = 16_384
    /// Types and modules around a Swift class that stands inside of others.
    static let around = 8
}

/// The classes that were read, for the next searches in the same program. Only those that lie in a loaded file: one that was
/// made while the program runs can go, and another one can come to its place.
public struct ObjectKindStore: Sendable, PointerMapPrivate {
    static let most = 4_096, mostLetters = 4 << 20

    private(set) var modules: UInt64?
    private(set) var classes: [UInt64: ObjectClass] = [:]
    private(set) var types: [UInt64: ObjectType] = [:]
    private var letters = 0

    public init() {}

    public var count: Int { classes.count + types.count }

    /// Another list of modules: what was known may be something else now.
    mutating func fit(_ number: UInt64) {
        if modules != number { self = ObjectKindStore() }
        modules = number
    }

    /// Full: it begins anew.
    private mutating func makeRoom(_ new: Int) {
        if count >= Self.most || letters + new > Self.mostLetters { (classes, types, letters) = ([:], [:], 0) }
        letters += new
    }

    mutating func keep(_ one: ObjectClass, at address: UInt64) {
        makeRoom(one.name.utf8.count)
        classes[address] = one
    }

    mutating func keep(_ one: ObjectType, at address: UInt64) {
        makeRoom(one.name.utf8.count + (one.above?.utf8.count ?? 0))
        types[address] = one
    }
}

/// A class of Objective-C or Swift whose own record fits. Those above it were not looked at yet.
struct ObjectClass: Equatable, Sendable, PointerMapPrivate {
    let name: String
    let isSwift: Bool
    let size: UInt64
    /// Nought: none.
    let above: UInt64
}

/// A class of C++ by its type record.
struct ObjectType: Equatable, Sendable, PointerMapPrivate {
    let name: String
    let above: String?
}
