import Foundation

/// All structures as plain values, for the file of a saved list. Flat: structures name each other by their number in
/// `structures`, so no depth of a file is a depth of a call. The version and the size of the file are the file's matter.
public struct StructureSaved: Codable, Equatable, Sendable {
    public struct Structure: Codable, Equatable, Sendable {
        /// Nil: a local one, which exactly one field of the others leads to or holds.
        public var name: String?
        public var fields: [Field]

        public init(name: String?, fields: [Field]) { (self.name, self.fields) = (name, fields) }
    }

    /// Words, not cases, so that an unknown one is told with its place.
    public struct Field: Codable, Equatable, Sendable {
        public var offset: Int64
        public var name: String?
        /// The word of a `ValueType`, or "pointer", "text", "wideText", "bytes", "structure".
        public var type: String
        /// Text and bytes only.
        public var length: Int?
        public var show: String?
        public var color: String?
        /// The number of the structure a pointer leads to or that lies here.
        public var structure: Int?
        public var into: Int64?

        public init(offset: Int64, name: String? = nil, type: String, length: Int? = nil, show: String? = nil,
                    color: String? = nil, structure: Int? = nil, into: Int64? = nil) {
            (self.offset, self.name, self.type, self.length) = (offset, name, type, length)
            (self.show, self.color, self.structure, self.into) = (show, color, structure, into)
        }
    }

    public var structures: [Structure]

    public init(structures: [Structure] = []) { self.structures = structures }
}

public struct StructureSavedFault: Error, Equatable, Sendable {
    public enum Reason: Error, Equatable, Sendable {
        case type, length, show, color
        /// No structure has this number.
        case link
        /// A link at a type that has none, or a place to show to without a pointer.
        case linkOfOther
        /// A local structure with no field, with two, or only within itself.
        case owner
        case refused(StructureRefusal)
    }

    /// Counted from 0; nil when it is about all of them.
    public var structure: Int?
    public var field: Int?
    public let reason: Reason
}

public extension StructureList {
    var saved: StructureSaved {
        let ids = model.heads.keys.sorted { $0.number < $1.number }
        let numbers = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        return StructureSaved(structures: ids.map { id in
            let fields = self.fields(of: id).compactMap { self[$0] }.map { field in
                var saved = StructureSaved.Field(offset: field.offset, type: "")
                if !field.name.isEmpty { saved.name = field.name }
                if field.show != .usual { saved.show = field.show.rawValue }
                saved.color = field.color?.rawValue
                saved.structure = field.type.structure.flatMap { numbers[$0] }
                switch field.type {
                case .value(let kind): saved.type = kind.rawValue
                case .pointer(let link):
                    saved.type = "pointer"
                    if let into = link?.into, into != 0 { saved.into = into }
                case .text(let length): (saved.type, saved.length) = ("text", length)
                case .wideText(let length): (saved.type, saved.length) = ("wideText", length)
                case .bytes(let length): (saved.type, saved.length) = ("bytes", length)
                case .inner: saved.type = "structure"
                }
                return saved
            }
            return StructureSaved.Structure(name: owner(of: id) == nil ? name(of: id) : nil, fields: fields)
        })
    }

    /// A list of its own, with nothing to undo.
    init(_ saved: StructureSaved, limits: StructureLimits = StructureLimits()) throws(StructureSavedFault) {
        self.init(limits: limits)
        try add(saved)
        forgetSteps()
    }

    /// Adds all of them beside those that are there, as one act, or none. Gives the shared ones.
    @discardableResult
    mutating func add(_ saved: StructureSaved) throws(StructureSavedFault) -> [StructureID] {
        guard !saved.structures.isEmpty else { return [] }
        // Before anything is made of it.
        guard saved.structures.count <= limits.structures else {
            throw StructureSavedFault(reason: .refused(.tooManyStructures(limit: limits.structures)))
        }
        var all = 0
        for (at, structure) in saved.structures.enumerated() {
            guard structure.fields.count <= limits.fields else {
                throw StructureSavedFault(structure: at, reason: .refused(.tooManyFields(limit: limits.fields)))
            }
            all += structure.fields.count
        }
        guard all <= limits.allFields else {
            throw StructureSavedFault(reason: .refused(.tooManyFieldsInAll(limit: limits.allFields)))
        }
        try Self.checkOwners(saved)
        var fault: StructureSavedFault?
        do {
            return try act(.addStructures, saved.structures.count) { model, _ throws(StructureRefusal) in
                let ids = saved.structures.map { model.addStructure(StructureModel.Head(name: $0.name ?? "", owner: nil)) }
                for (at, structure) in saved.structures.enumerated() {
                    for (number, field) in structure.fields.enumerated() {
                        do throws(StructureSavedFault.Reason) {
                            let new = try Self.field(field, ids)
                            let id = model.addField(new, to: ids[at])
                            if let used = field.structure, saved.structures[used].name == nil {
                                model.set(ids[used], StructureModel.Head(name: "", owner: id))
                            }
                        } catch {
                            fault = StructureSavedFault(structure: at, field: number, reason: error)
                            throw .noSuchField
                        }
                    }
                }
                return zip(ids, saved.structures).filter { $1.name != nil }.map(\.0)
            }
        } catch {
            throw fault ?? StructureSavedFault(reason: .refused(error))
        }
    }

    /// Every local structure has one field, and going up from it ends at a shared one.
    private static func checkOwners(_ saved: StructureSaved) throws(StructureSavedFault) {
        var locals: [Int: [Int]] = [:], owned: Set<Int> = []
        for (at, structure) in saved.structures.enumerated() {
            for (number, field) in structure.fields.enumerated() {
                guard let used = field.structure else { continue }
                guard saved.structures.indices.contains(used) else {
                    throw StructureSavedFault(structure: at, field: number, reason: .link)
                }
                guard saved.structures[used].name == nil else { continue }
                guard owned.insert(used).inserted else {
                    throw StructureSavedFault(structure: at, field: number, reason: .owner)
                }
                locals[at, default: []].append(used)
            }
        }
        var open = saved.structures.indices.filter { saved.structures[$0].name != nil }, reached = Set(open)
        while let at = open.popLast() {
            // Each is owned once, so none comes twice.
            for local in locals[at] ?? [] where reached.insert(local).inserted { open.append(local) }
        }
        if let lost = saved.structures.indices.first(where: { !reached.contains($0) }) {
            throw StructureSavedFault(structure: lost, reason: .owner)
        }
    }

    private static func field(_ saved: StructureSaved.Field, _ ids: [StructureID]) throws(StructureSavedFault.Reason) -> StructureField {
        let type: StructureType
        switch (saved.type, saved.length) {
        case ("pointer", nil): type = .pointer(saved.structure.map { StructureLink(ids[$0], into: saved.into ?? 0) })
        case ("structure", nil):
            guard let structure = saved.structure else { throw .link }
            type = .inner(ids[structure])
        case ("text", let length?): type = .text(length)
        case ("wideText", let length?): type = .wideText(length)
        case ("bytes", let length?): type = .bytes(length)
        case ("text", nil), ("wideText", nil), ("bytes", nil): throw .length
        case (let word, let length):
            guard let kind = ValueType(rawValue: word) else {
                throw word == "pointer" || word == "structure" ? .length : .type
            }
            guard length == nil else { throw .length }
            type = .value(kind)
        }
        guard type.structure != nil || saved.structure == nil else { throw .linkOfOther }
        if saved.into != nil {
            guard case .pointer(_?) = type else { throw .linkOfOther }
        }
        let show = try word(saved.show, or: .show) ?? KeptShow.usual
        return StructureField(offset: saved.offset, name: saved.name ?? "", type: type, show: show,
                              color: try word(saved.color, or: .color))
    }

    private static func word<Word: RawRepresentable>(_ text: String?, or reason: StructureSavedFault.Reason)
        throws(StructureSavedFault.Reason) -> Word? where Word.RawValue == String {
        guard let text else { return nil }
        guard let word = Word(rawValue: text) else { throw reason }
        return word
    }
}
