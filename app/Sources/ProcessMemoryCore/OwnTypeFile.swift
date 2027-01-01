import Foundation

/// One type of one's own as it is written down, in the settings and in a saved list:
///
///     { "version": 1, "id": "0F1E…", "name": "Health", "type": "int32", "turned": true, "formula": "value / 8" }
///
/// "turned" stands there only when true, and "back" only when a person typed it. Plain values, so nothing is checked yet.
public struct OwnTypeSaved: Codable, Equatable, Sendable, PointerMapPrivate {
    public static let version = 1

    public var version: Int
    public var id: UUID
    public var name: String
    /// The word of a `ValueType`.
    public var type: String
    public var turned: Bool?
    public var formula: String
    public var back: String?

    public init(_ type: OwnType) {
        (version, id, name, self.type, formula) = (Self.version, type.id, type.name, type.type.rawValue, type.formula)
        turned = type.isTurned ? true : nil
        back = type.isBackWorkedOut ? nil : type.back
    }
}

/// An entry that was left out.
public struct OwnTypeLeft: Equatable, Sendable, PointerMapPrivate {
    public enum Reason: Equatable, Sendable, PointerMapPrivate {
        /// A field is missing or is something else, or the kind of number is not known.
        case broken
        case version(Int)
        case refused(OwnTypeFault)
        /// It and all behind it were not looked at.
        case rest
    }

    /// 1 for the first entry.
    public let number: Int
    /// As the file has it; nil when it says none.
    public let name: String?
    public let reason: Reason
}

/// #3539: the types of one's own, in the order they were made. Written down as a list of `OwnTypeSaved`.
///
/// Reading one that somebody else wrote runs nothing: a formula is read into steps and not one is taken. How long it takes is bounded by
/// `limit` and `looked` for the entries and by the limits of `ScanFormula` and `OwnNameRule` for each.
public struct OwnTypes: Codable, Equatable, Sendable, PointerMapPrivate {
    public static let limit = 64
    /// Entries that are looked at, with those that are left out.
    static let looked = 256

    public private(set) var all: [OwnType] = []
    /// What the last reading left out. Not written down.
    public private(set) var left: [OwnTypeLeft] = []

    public init() {}

    public subscript(id: UUID) -> OwnType? { all.first { $0.id == id } }

    /// Adds it, or puts it in the place of the one with its id.
    public mutating func put(_ type: OwnType) throws(OwnTypeFault) {
        let key = OwnNameRule.key(type.name), at = all.firstIndex { $0.id == type.id }
        guard !all.contains(where: { $0.id != type.id && OwnNameRule.key($0.name) == key }) else { throw .taken }
        if let at {
            all[at] = type
        } else {
            guard all.count < Self.limit else { throw .tooMany(limit: Self.limit) }
            all.append(type)
        }
    }

    public mutating func remove(_ id: UUID) { all.removeAll { $0.id == id } }

    /// #3573: all of it or nothing: two may change their names with each other, and one may go to make room. One that is not there is added.
    mutating func change(delete: Set<UUID>, put: [OwnType]) throws(OwnTypeFault) {
        var new = all.filter { !delete.contains($0.id) }
        for type in put { if let at = new.firstIndex(where: { $0.id == type.id }) { new[at] = type } else { new.append(type) } }
        guard Set(new.map { OwnNameRule.key($0.name) }).count == new.count else { throw .taken }
        guard new.count <= Self.limit else { throw .tooMany(limit: Self.limit) }
        all = new
    }

    // MARK: Written down

    public func encode(to encoder: any Encoder) throws {
        var list = encoder.unkeyedContainer()
        for type in all { try list.encode(OwnTypeSaved(type)) }
    }

    /// Throws only when it is no list at all. One entry that cannot be read never costs the others.
    public init(from decoder: any Decoder) throws {
        var list = try decoder.unkeyedContainer(), number = 0
        while !list.isAtEnd {
            number += 1
            guard all.count < Self.limit, number <= Self.looked else {
                left.append(OwnTypeLeft(number: number, name: nil, reason: .rest))
                return
            }
            // "null" would be refused before `Entry` is asked.
            if try list.decodeNil() {
                left.append(OwnTypeLeft(number: number, name: nil, reason: .broken))
                continue
            }
            let entry = try list.decode(Entry.self)
            do throws(Stop) { try take(entry) } catch { left.append(OwnTypeLeft(number: number, name: entry.name, reason: error.reason)) }
        }
    }

    private struct Stop: Error { let reason: OwnTypeLeft.Reason }

    /// Never throws, so that the list goes on behind it. The version is looked at first: another one may have other fields.
    private struct Entry: Decodable {
        private enum Key: String, CodingKey { case version, name }
        var version: Int?
        var name: String?
        var saved: OwnTypeSaved?

        init(from decoder: any Decoder) throws {
            guard let fields = try? decoder.container(keyedBy: Key.self) else { return }
            version = try? fields.decode(Int.self, forKey: .version)
            name = try? fields.decode(String.self, forKey: .name)
            if version == OwnTypeSaved.version { saved = try? OwnTypeSaved(from: decoder) }
        }
    }

    private mutating func take(_ entry: Entry) throws(Stop) {
        if let version = entry.version, version != OwnTypeSaved.version { throw Stop(reason: .version(version)) }
        guard let saved = entry.saved, let kind = ValueType(rawValue: saved.type), self[saved.id] == nil else { throw Stop(reason: .broken) }
        do throws(OwnTypeFault) {
            try put(try OwnType(id: saved.id, name: saved.name, type: kind, isTurned: saved.turned ?? false, formula: saved.formula, back: saved.back))
        } catch { throw Stop(reason: .refused(error)) }
    }
}
