import Foundation

/// #3573: the types of the settings, as the text under their one key: a list of `OwnTypeSaved`. What cannot be read goes back into the
/// text as it is, behind the types; a text that is no such list goes back as one entry of the new one.
public struct OwnTypesKept: Equatable, Sendable, PointerMapPrivate {
    /// Bytes of the whole text. 64 types need much less.
    public static let limit = 1_000_000
    /// The text is longer than `limit`: it was not looked at, and nothing is saved over it.
    public struct TooLong: Error, Equatable, Sendable {}

    public private(set) var types = OwnTypes()
    /// What stands for `types.left`, with all that lies behind a `.rest`.
    private(set) var raw: [KeptJSON] = []
    public private(set) var isTooLong = false
    public var leftCount: Int { raw.count }

    private static var limits: KeptFileLimits {
        var limits = KeptFileLimits()
        (limits.bytes, limits.text) = (limit, limit)
        return limits
    }

    public init() {}

    /// Runs nothing of it, see `OwnTypes`.
    public init(reading text: String) {
        guard text.utf8.count <= Self.limit else {
            isTooLong = true
            return
        }
        guard !text.allSatisfy(\.isWhitespace) else { return }
        let bytes = Array(text.utf8)
        var entries = [KeptJSON.text(text)]
        if case .array(let all)? = try? KeptJSONReader.read(bytes, limits: Self.limits) { entries = all }
        // Both read the same entries, also of a text that was no list.
        guard let list = try? KeptJSONWriter.write(.array(entries), limits: Self.limits), let types = try? JSONDecoder().decode(OwnTypes.self, from: Data(list)) else {
            raw = entries
            return
        }
        self.types = types
        for left in types.left where entries.indices.contains(left.number - 1) {
            if left.reason == .rest { raw += entries[(left.number - 1)...] } else { raw.append(entries[left.number - 1]) }
        }
    }

    public func written() throws(TooLong) -> String {
        guard !isTooLong, let bytes = try? KeptJSONWriter.write(.array(types.all.map { OwnTypesWritten.json($0, $0.id) } + raw), limits: Self.limits) else { throw TooLong() }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// All of it or nothing.
    public mutating func change(delete: Set<UUID>, put: [OwnType]) throws(OwnTypeFault) { try types.change(delete: delete, put: put) }
}

public extension OwnTypes {
    /// Names as they are compared in `put`; also of one that is still being typed.
    static func areSame(_ a: String, _ b: String) -> Bool {
        func key(_ name: String) -> String { OwnNameRule.key(name.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return key(a) == key(b)
    }
}

/// #3573: one number in memory, as a type shows it, and what is written when that is typed again.
public struct OwnTypeCheck: Equatable, Sendable, PointerMapPrivate {
    public let shown: Result<String, OwnTypeMiss>
    /// Nil: nothing is shown that could be typed.
    public let back: Result<String, OwnTypeMiss>?
    /// It ends where it began.
    public let isHome: Bool
}

public extension OwnType {
    /// `text`: a number as a plain row of this kind takes it.
    func check(_ text: String, locale: Locale) throws(KeptMiss) -> OwnTypeCheck {
        let own = try KeptValue.bytes(text, kind: type, hex: false, locale: locale)
        let seen: [UInt8], shown: String
        do throws(OwnTypeMiss) {
            seen = try self.seen(turned(own))
            shown = try self.text(turned(own), locale: locale)
        } catch { return OwnTypeCheck(shown: .failure(error), back: nil, isHome: false) }
        do throws(OwnTypeMiss) {
            let made = turned(try memory(seen))
            var isHome = made == own
            if let a = KeptValue.number(made, type), let b = KeptValue.number(own, type), Self.isSame(a, b, loss: type == .float ? 1e-6 : 1e-12) { isHome = true }
            return OwnTypeCheck(shown: .success(shown), back: .success(KeptValue.text(made, kind: type, hex: false, locale: locale) ?? ""), isHome: isHome)
        } catch { return OwnTypeCheck(shown: .success(shown), back: .failure(error), isHome: false) }
    }
}

public extension KeptList {
    /// How many rows have each type; two versions of one type are two.
    var ownTypeCounts: [OwnType: Int] {
        var counts: [OwnType: Int] = [:]
        tree.walk { id, _ in
            if let type = self[id]?.data?.kind.asOwnType { counts[type, default: 0] += 1 }
            return true
        }
        return counts
    }

    /// #3590: more types than a file can have are refused before any row comes. Those that are there already never stand in the way.
    func checkTypes(leaving: [KeptContent] = [], adding: [KeptContent]) throws(KeptRefusal) {
        let new = adding.compactMap { $0.data?.kind.asOwnType }
        guard !new.isEmpty else { return }
        var counts = ownTypeCounts
        let before = counts.count
        for type in leaving.compactMap({ $0.data?.kind.asOwnType }) { counts[type, default: 0] -= 1 }
        for type in new { counts[type, default: 0] += 1 }
        let after = counts.values.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
        guard after <= max(OwnTypesPart.limit, before) else { throw .tooManyTypes(limit: OwnTypesPart.limit) }
    }

    /// As `follow(_:)`, for several types in one act.
    mutating func follow(_ types: [OwnType]) throws(KeptRefusal) {
        let new = Dictionary(types.map { ($0.id, $0) }) { _, last in last }
        var rows: Set<KeptID> = []
        tree.walk { id, _ in
            if let own = self[id]?.data?.kind.asOwnType, let type = new[own.id], type != own { rows.insert(id) }
            return true
        }
        if !rows.isEmpty { try follow(rows, new) }
    }
}
