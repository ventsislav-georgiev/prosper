import Foundation

/// An entry of a file that is no name, or one that cannot be taken.
public struct OwnNameLeft: Equatable, Sendable, PointerMapPrivate {
    public enum Part: String, CaseIterable, Sendable { case name, note, color, place, build, text, builds }

    public enum Reason: Equatable, Sendable, PointerMapPrivate {
        case missing(Part)
        case wrong(Part)
        case refused(OwnNameRefusal)
    }

    /// 1 for the first entry of the file.
    public let number: Int
    /// As the file has it; nil when it says none. For drawing take `OwnNamesWords.left`.
    public let name: String?
    public let reason: Reason
}

/// #3427: the part "names" of a saved list, there only when there are some:
///
///     "names": [
///       { "build": "0F1E…", "color": "red", "name": "playerHealth", "note": "", "place": "program+1A20" },
///       { "builds": ["0F1E…"], "name": "ammo", "text": "[playerHealth+8]+10" }
///     ]
///
/// #3504: a note that stands alone has no "name". A Prosper before it counts such an entry with those it cannot read, and keeps it.
/// Names of "this run only" are not written: they would mean nothing. One entry that cannot be read never costs the others.
public struct OwnNamesPart: Equatable, Sendable, PointerMapPrivate {
    public internal(set) var names: [OwnName] = []
    public internal(set) var left: [OwnNameLeft] = []
    /// The entries of `left`. They go back into the file as they are, until the person's own list takes its place.
    var raw: [KeptJSON] = []

    init() {}

    public init(_ own: OwnNames) {
        names = own.ids.compactMap { own[$0] }.filter { $0.place.mark != .thisRun }
    }

    public var isEmpty: Bool { names.isEmpty && raw.isEmpty }

    // MARK: Writing

    var json: KeptJSON {
        let own = Set(names.map { OwnNameRule.key($0.name) })
        let made: [KeptJSON] = names.compactMap { name in
            var fields = name.extra.fields
            if !name.name.isEmpty { fields["name"] = .text(name.name) }
            if !name.note.isEmpty { fields["note"] = .text(name.note) }
            if let color = name.color { fields["color"] = .text(color.rawValue) }
            switch name.place {
            case .fixed(let library, let build, let offset):
                fields["place"] = .text(PlaceText.whole(KeptPlace.library(library, offset).withoutHome))
                fields["build"] = .text(build.uuidString)
            case .workedOut(let text, let builds, _):
                fields["text"] = .text(Self.withoutHome(text, own))
                if !builds.isEmpty { fields["builds"] = .array(builds.map(\.uuidString).sorted().map { .text($0) }) }
            case .thisRun: return nil
            }
            return .object(fields)
        }
        return .array(together(made))
    }

    /// #3454: what could not be read stands where it stood.
    private func together(_ made: [KeptJSON]) -> [KeptJSON] {
        guard !raw.isEmpty else { return made }
        let places = raw.indices.map { (at: left.indices.contains($0) ? left[$0].number - 1 : .max, raw: $0) }.sorted { ($0.at, $0.raw) < ($1.at, $1.raw) }
        var result: [KeptJSON] = [], next = 0
        for place in places {
            while next < made.count, result.count < place.at {
                result.append(made[next])
                next += 1
            }
            result.append(raw[place.raw])
        }
        return result + made[next...]
    }

    /// As `KeptPlace.withoutHome`, for each library in an address text.
    static func withoutHome(_ text: String, _ own: Set<String>) -> String {
        var units = Array(text.utf16)
        for token in AddressLexer(text).tokens.reversed() {
            let name: String
            switch token.kind {
            case .word(let word): name = word
            case .quoted(let word, _): name = word
            default: continue
            }
            guard name.contains("/"), !own.contains(OwnNameRule.key(name)), token.range.upperBound <= units.count,
                  case .library(.named(let short)) = KeptPlace.library(.named(name), .zero).withoutHome.base, short != name,
                  let written = AddressText.written(short) else { continue }
            units.replaceSubrange(token.range, with: Array(written.utf16))
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: Reading

    init(reading entries: [KeptJSON], limit: Int = OwnNamesLimits().names) {
        var known: Set<String> = []
        for (at, entry) in entries.enumerated() {
            var fields: [String: KeptJSON] = if case .object(let fields) = entry { fields } else { [:] }
            var name: String? = nil
            if case .text(let text)? = fields["name"] { name = text }
            do throws(Stop) {
                guard names.count < limit else { throw Stop(.refused(.tooMany(limit: limit))) }
                let own = try Self.name(&fields)
                guard own.name.isEmpty || known.insert(OwnNameRule.key(own.name)).inserted else { throw Stop(.refused(.taken)) }
                names.append(own)
            } catch {
                left.append(OwnNameLeft(number: at + 1, name: name, reason: error.reason))
                raw.append(entry)
            }
        }
    }

    private struct Stop: Error, PointerMapPrivate {
        let reason: OwnNameLeft.Reason
        init(_ reason: OwnNameLeft.Reason) { self.reason = reason }
    }

    private static func text(_ fields: inout [String: KeptJSON], _ part: OwnNameLeft.Part) throws(Stop) -> String? {
        guard let value = fields.removeValue(forKey: part.rawValue) else { return nil }
        guard case .text(let text) = value else { throw Stop(.wrong(part)) }
        return text
    }

    private static func name(_ fields: inout [String: KeptJSON]) throws(Stop) -> OwnName {
        let typed = try text(&fields, .name), name: String, note = try text(&fields, .note) ?? ""
        guard typed != nil || !OwnName.isBlank(note) else { throw Stop(.missing(.name)) }
        do throws(OwnNameRefusal) {
            name = if let typed { try OwnNameRule(typed).name } else { "" }
            try OwnNames.check(note: note)
        } catch { throw Stop(.refused(error)) }
        var color: KeptColor?
        if let word = try text(&fields, .color) {
            color = KeptColor(rawValue: word)
            guard color != nil else { throw Stop(.wrong(.color)) }
        }
        var own = OwnName(name, try place(&fields), note: note, color: color)
        own.extra = KeptExtra(fields)
        return own
    }

    private static func place(_ fields: inout [String: KeptJSON]) throws(Stop) -> OwnNamePlace {
        if let text = try text(&fields, .text) {
            // Two places are none.
            guard fields["place"] == nil, fields["build"] == nil else { throw Stop(.wrong(.place)) }
            let read = AddressText(text)
            if let mistake = read.mistake { throw Stop(.refused(.address(.mistake(mistake, fix: nil)))) }
            guard read.tree != nil else { throw Stop(.wrong(.text)) }
            var builds: Set<UUID> = []
            if let all = fields.removeValue(forKey: "builds") {
                guard case .array(let items) = all else { throw Stop(.wrong(.builds)) }
                for item in items {
                    guard case .text(let word) = item, let build = UUID(uuidString: word) else { throw Stop(.wrong(.builds)) }
                    builds.insert(build)
                }
            }
            return .workedOut(text, builds: builds, run: nil)
        }
        guard let typed = try text(&fields, .place) else { throw Stop(.missing(.place)) }
        guard let word = try text(&fields, .build) else { throw Stop(.missing(.build)) }
        guard let build = UUID(uuidString: word) else { throw Stop(.wrong(.build)) }
        guard let place = try? KeptText.place(typed), case .library(let library) = place.base,
              let offset = place.offset.adding(place.added) else { throw Stop(.wrong(.place)) }
        return .fixed(library, build: build, offset: offset)
    }
}

/// #3427: what taking the names of a file into the own ones will do, for a question to the person. Made by `OwnNames.merged`.
public struct OwnNamesMerge: Equatable, Sendable, PointerMapPrivate {
    /// For names that are there with another place. `both`: the file's one gets a number behind it.
    public enum Choice: CaseIterable, Sendable { case mine, theirs, both }

    struct Meeting: Equatable, Sendable, PointerMapPrivate {
        let at: Int
        let id: OwnNameID
        let mine: OwnName
    }

    let part: OwnNamesPart
    var added: [Int] = []
    var same: [Meeting] = []
    var other: [Meeting] = []

    init(part: OwnNamesPart) { self.part = part }

    /// Names that will come, that are there already, and that are there with another place.
    public var addedCount: Int { added.count }
    public var sameCount: Int { same.count }
    public var otherCount: Int { other.count }
}

extension OwnNamesPart {
    /// Two files in one, for a list whose names nobody has opened. Nil when it is more than there can be.
    static func joined(_ mine: OwnNamesPart, _ theirs: OwnNamesPart, _ choice: KeptMerge.Choice) -> OwnNamesPart? {
        if theirs.isEmpty { return mine }
        if mine.isEmpty { return theirs }
        var own = OwnNames()
        do throws(OwnNameRefusal) {
            try own.open(mine)
            try own.merge(try own.merged(with: theirs), choice == .mine ? .mine : .theirs)
        } catch { return nil }
        var result = OwnNamesPart(own)
        let more = zip(theirs.left, theirs.raw).filter { !mine.raw.contains($0.1) }
        (result.left, result.raw) = (mine.left + more.map(\.0), mine.raw + more.map(\.1))
        return result
    }
}

public extension OwnNamesPart {
    /// #3454: only what could not be read.
    var unread: OwnNamesPart {
        var part = OwnNamesPart()
        (part.left, part.raw) = (left, raw)
        return part
    }

    /// With what could not be read of another part too, each entry once.
    func joining(unread more: OwnNamesPart) -> OwnNamesPart {
        guard !more.left.isEmpty else { return self }
        var result = self
        for (at, one) in more.left.enumerated() {
            if more.raw.indices.contains(at) {
                guard !raw.contains(more.raw[at]) else { continue }
                result.raw.append(more.raw[at])
            }
            result.left.append(one)
        }
        return result
    }
}
