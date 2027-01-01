import Foundation

// #3568: a type of one's own in the kept list. The row carries all of it, so it goes on working when the type is deleted. A changed type
// reaches the rows that have it by its id, see `KeptList.follow`.

extension OwnType: Hashable {
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public extension OwnType {
    /// True: the shown number goes up when the one in memory does. Nil: that is not known, or the bytes are turned, and then a comparison
    /// of the memory says nothing.
    var rises: Bool? { isTurned ? nil : links.flatMap(OwnTypeLink.rises) }
}

public extension OwnType {
    /// The shown number in its bytes; nil where the formula has no answer.
    func shownNumber(_ bytes: [UInt8]) -> (bytes: [UInt8], type: ValueType)? { (try? seen(bytes)).map { ($0, shown) } }
}

extension OwnTypeMiss {
    /// As the list says it of a row.
    var kept: KeptMiss { if case .value(let reason) = self { reason } else { .ownType(self) } }
}

public extension KeptKind {
    var asOwnType: OwnType? { if case .ownType(let type) = self { type } else { nil } }
    /// "+5" calculates; of all others it is a text, or nothing.
    var calculates: Bool {
        switch self {
        case .number, .ownType: true
        case .text, .bytes, .bits: false
        }
    }
}

extension OwnType {
    func keptChange(_ text: String, own: [UInt8]?, locale: Locale) throws(KeptMiss) -> [UInt8] {
        do throws(OwnTypeMiss) {
            // Otherwise "+5" over a number that the formula has no answer for would be told as one that was never read.
            if canBeWritten, let own, let sign = text.trimmingCharacters(in: .whitespacesAndNewlines).first, "+*/".contains(sign) { _ = try seen(own) }
            return try change(text, own: own, locale: locale)
        } catch { throw error.kept }
    }

    /// See `KeptList.tries`.
    func tries(_ text: String, locale: Locale) throws(KeptMiss) -> Bool {
        guard canBeWritten else { throw .ownType(.noWayBack) }
        guard let sign = text.trimmingCharacters(in: .whitespacesAndNewlines).first, "+*/".contains(sign) else {
            _ = try keptChange(text, own: nil, locale: locale)
            return false
        }
        let nought = [UInt8](repeating: 0, count: shown.size)
        do throws(KeptMiss) {
            if try KeptValue.change(text, own: nought, kind: shown, hex: false, locale: locale, stops: true) == nought { return true }
        } catch {
            guard error == .atLimit else { throw error }
        }
        let zero = [UInt8](repeating: 0, count: type.size)
        guard (try? seen(zero)) != nil else { return false }
        do throws(OwnTypeMiss) { _ = try change(text, own: zero, locale: locale) } catch {
            // "+3" of something that is shown times 8 never works. What does not fit at nought can fit elsewhere.
            guard error != .neverShown else { throw error.kept }
        }
        return false
    }
}

public extension KeptList {
    /// Why a value that was read has no text; nil when it has one or was not read.
    func whyNoText(of id: KeptID) -> String? {
        guard let type = self[id]?.data?.kind.asOwnType, case .bytes(let bytes)? = state(of: id) else { return nil }
        do throws(OwnTypeMiss) { _ = try type.seen(bytes) } catch { return OwnTypeWords.miss(error) }
        return nil
    }

    /// The types that its rows have, each once, in the order of the rows.
    var ownTypes: [OwnType] {
        var known: Set<OwnType> = [], result: [OwnType] = []
        tree.walk { id, _ in
            if let type = self[id]?.data?.kind.asOwnType, known.insert(type).inserted { result.append(type) }
            return true
        }
        return result
    }

    /// The type was changed: all rows that have it, by its id, take it as one act. None has it: nothing is done. A type that was deleted
    /// needs no call: its rows keep what they had.
    mutating func follow(_ type: OwnType) throws(KeptRefusal) {
        var rows: Set<KeptID> = []
        tree.walk { id, _ in
            if let own = self[id]?.data?.kind.asOwnType, own.id == type.id, own != type { rows.insert(id) }
            return true
        }
        if !rows.isEmpty { try setKind(rows, .ownType(type)) }
    }
}

// MARK: - the part "types" of a file

/// What a file has of types beside those that its rows carry.
public struct OwnTypesPart: Equatable, Sendable, PointerMapPrivate {
    /// Of types in one file, as many as a person can have.
    public static let limit = OwnTypes.limit
    public internal(set) var left: [OwnTypeLeft] = []
    /// The entries that were left out, also those behind a `.rest`. They go back into the file as they are.
    var raw: [KeptJSON] = []
    /// Entries that are right but that no row has. They go back too.
    var unused: [KeptJSON] = []

    public var isEmpty: Bool { raw.isEmpty && unused.isEmpty }
    public var leftCount: Int { raw.count }

    static func joined(_ mine: OwnTypesPart, _ theirs: OwnTypesPart) -> OwnTypesPart {
        var result = mine
        result.left += theirs.left.filter { !mine.left.contains($0) }
        result.raw += theirs.raw.filter { !mine.raw.contains($0) }
        result.unused += theirs.unused.filter { !mine.unused.contains($0) }
        return result
    }
}

/// The types of the rows, and the id that each has in the file: of two that differ and have one id, the second gets the next free one.
struct OwnTypesWritten: PointerMapPrivate {
    private(set) var ids: [OwnType: UUID] = [:]
    private(set) var json: [KeptJSON] = []

    /// Nil: more than `OwnTypesPart.limit`.
    init?(_ lines: [KeptLine], _ part: OwnTypesPart) {
        var used: Set<UUID> = []
        for case let type? in lines.lazy.map({ $0.content.data?.kind.asOwnType }) where ids[type] == nil {
            guard ids.count < OwnTypesPart.limit else { return nil }
            var id = type.id
            // Ends: there are fewer types than last bytes.
            while !used.insert(id).inserted { id = Self.next(id) }
            ids[type] = id
            json.append(Self.json(type, id))
        }
        json += part.raw + part.unused
    }

    private static func next(_ id: UUID) -> UUID {
        var bytes = id.uuid
        bytes.15 &+= 1
        return UUID(uuid: bytes)
    }

    /// The fields of `OwnTypeSaved`.
    private static func json(_ type: OwnType, _ id: UUID) -> KeptJSON {
        let saved = OwnTypeSaved(type)
        var fields: [String: KeptJSON] = ["version": .number("\(saved.version)"), "id": .text(id.uuidString), "name": .text(saved.name),
                                          "type": .text(saved.type), "formula": .text(saved.formula)]
        if let turned = saved.turned { fields["turned"] = .bool(turned) }
        if let back = saved.back { fields["back"] = .text(back) }
        return .object(fields)
    }
}

/// Reads the part. Never throws: a broken entry never costs the rows. Each formula is read into steps, and none is run.
struct OwnTypesReading: PointerMapPrivate {
    /// Entries that are looked at, with those that are left out.
    static let looked = 256
    private(set) var types: [UUID: OwnType] = [:]
    private var good: [(id: UUID, raw: KeptJSON)] = []
    private var part = OwnTypesPart()

    private struct Stop: Error, PointerMapPrivate { let reason: OwnTypeLeft.Reason }

    init(_ json: KeptJSON) {
        guard case .array(let entries) = json else {
            part.raw = [json]
            part.left = [OwnTypeLeft(number: 1, name: nil, reason: .broken)]
            return
        }
        for (at, entry) in entries.enumerated() {
            guard types.count < OwnTypesPart.limit, at < Self.looked else {
                part.left.append(OwnTypeLeft(number: at + 1, name: nil, reason: .rest))
                part.raw += entries[at...]
                return
            }
            do throws(Stop) {
                let type = try Self.type(entry)
                guard types[type.id] == nil else { throw Stop(reason: .broken) }
                types[type.id] = type
                good.append((type.id, entry))
            } catch {
                var name: String?
                if case .object(let fields) = entry { name = fields["name"]?.text }
                part.left.append(OwnTypeLeft(number: at + 1, name: name, reason: error.reason))
                part.raw.append(entry)
            }
        }
    }

    /// What goes back into the file beside the types of its rows.
    func part(_ lines: [KeptLine]) -> OwnTypesPart {
        let used = Set(lines.compactMap { $0.content.data?.kind.asOwnType?.id })
        var part = part
        part.unused = good.filter { !used.contains($0.id) }.map(\.raw)
        return part
    }

    private static func type(_ entry: KeptJSON) throws(Stop) -> OwnType {
        guard case .object(let fields) = entry, case .number(let digits)? = fields["version"], let version = Int(digits) else { throw Stop(reason: .broken) }
        guard version == OwnTypeSaved.version else { throw Stop(reason: .version(version)) }
        guard let id = fields["id"]?.text.flatMap(UUID.init(uuidString:)), let name = fields["name"]?.text, let type = fields["type"]?.text.flatMap(ValueType.init),
              let formula = fields["formula"]?.text else { throw Stop(reason: .broken) }
        var isTurned = false
        switch fields["turned"] {
        case nil: break
        case .bool(let turned)?: isTurned = turned
        default: throw Stop(reason: .broken)
        }
        let back = fields["back"]?.text
        guard fields["back"] == nil || back != nil else { throw Stop(reason: .broken) }
        do throws(OwnTypeFault) { return try OwnType(id: id, name: name, type: type, isTurned: isTurned, formula: formula, back: back) } catch {
            throw Stop(reason: .refused(error))
        }
    }
}

private extension KeptJSON {
    var text: String? { if case .text(let text) = self { text } else { nil } }
}
