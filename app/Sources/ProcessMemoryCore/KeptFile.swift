import Foundation

/// The program that a list was made with: a hint for the person. Nothing is ever opened, chosen or compared because of it.
public struct KeptFileProgram: Equatable, Sendable {
    /// Its last part only, should it be a path.
    public let name: String
    /// Nil when there is none, and for a text that can be none.
    public let bundleID: String?
    var extra = KeptExtra()

    public init(name: String, bundleID: String? = nil) {
        self.name = PlaceLibraries.lastPart(name)
        self.bundleID = bundleID.flatMap { id in
            let isID = !id.isEmpty && id.utf8.count <= 255 && id.unicodeScalars.allSatisfy {
                PlaceWord.isDigit($0, 36) || ".-_".unicodeScalars.contains($0)
            }
            return isID ? id : nil
        }
    }
}

/// What a file holds beside its rows. The list carries it, so its undo covers it too.
public struct KeptFrame: Equatable, Sendable {
    public static let notesLimit = 1_000_000

    public internal(set) var notes = ""
    public internal(set) var program: KeptFileProgram?
    /// #3427: own names as the file has them. Whoever has opened them in `OwnNames` hands those in when it writes.
    public internal(set) var names = OwnNamesPart()
    /// #3568: types of a file that no row has, or that could not be read.
    public internal(set) var types = OwnTypesPart()
    var extra = KeptExtra()
}

public struct KeptFileLimits: Equatable, Sendable {
    public var list: KeptLimits
    /// Of the whole file.
    public var bytes = 50_000_000
    /// Bytes of one text.
    var text = KeptFrame.notesLimit
    /// Texts, numbers, lists and objects together.
    var values = 1_000_000
    /// One inside the other: two for each row, and room for fields we do not know.
    var nesting: Int { 32 + 2 * max(0, min(list.depth, 100)) }

    public init(list: KeptLimits = KeptLimits()) { self.list = list }
}

/// Whether the values last read go into the file. They can be private.
public enum KeptFileValues: Sendable {
    case none, numbers
    /// Texts and bytes too: a second yes.
    case all

    /// Each kind says here on which side it is.
    func takes(_ kind: KeptKind) -> Bool {
        switch kind {
        case .number, .bits, .ownType: self != .none
        case .text, .bytes: self == .all
        }
    }
}

/// Why a file was not taken, or not written. Carries nothing of its text.
public struct KeptFileFault: Error, Equatable, Sendable {
    public enum Spot: Equatable, Sendable {
        case file
        /// Of the text; 1 for the first.
        case line(Int)
        /// From the top, with all rows inside of others; 1 for the first.
        case row(Int)
    }

    public enum Part: String, CaseIterable, Sendable {
        case format, version, rows, name, type, place, show, color, choices, value, notes, program, bundle
        case length, ended, first, steps
    }

    public enum Reason: Equatable, Sendable {
        case notOurs, damaged, twice, nested, tooLong
        case tooLarge(limit: Int)
        case newer(version: Int)
        case missing(Part)
        /// Another type, or a word that means nothing there.
        case wrong(Part)
        case tooManyRows(limit: Int)
        case tooDeep(limit: Int)
        case address(PlaceRefusal.Reason)
        case tooManyTypes(limit: Int)
    }

    public let spot: Spot
    public let reason: Reason
}

/// #3393: a saved list:
///
///     {
///       "format": "Process Lab list",
///       "notes": "",
///       "program": { "bundle": "com.example.game", "name": "Game" },
///       "rows": [
///         { "color": "red", "name": "Player", "rows": [
///           { "choices": [["0", "Dead"]], "name": "Health", "place": "program+1A20", "show": "hex", "type": "int32" }
///         ], "type": "group" }
///       ],
///       "version": 1
///     }
///
/// A text has "type": "utf8" or "utf16", "length": 32 (in bytes) and "ended": true; a row of bytes "type": "bytes" and "length"; bits have
/// "type": "bits", "first": 3 (of the byte at the address) and "length": 12 (in bits); a pointer row "steps": ["+F0", "-8"]. A file with one of them is of version 2, which older readers refuse: they would take a pointer
/// row for its base. All others stay version 1, as they were.
///
/// #3568: a row of an own type has "own": the id of an entry of "types", beside the "type" of the number in memory. Such a file is of
/// version 3. Where the entry is missing or broken, the row shows that number, and both go back into the file as they came.
///
/// Places, types, looks and colours are spelled as in `KeptText`. Only format, version, rows, and each row's name, type and
/// place have to be there. A "value" is there only when somebody asked for it. That a value is held is never in it, and no field
/// leads to a write.
public struct KeptFile: Equatable, Sendable {
    static let format = "Process Lab list"
    /// #3468: "panel": true, of a row that stands in the small panel. Older readers keep it as a field they do not know.
    private static let panel = "panel"
    // #3508: "below": ["hold", "letgo", "value", "hide"], of a row that hands these on to the rows below it. Older readers keep it too.
    /// The highest that is read. The lowest that can hold the rows is written.
    public static let version = 3
    static let own = "own", types = "types"

    public internal(set) var lines: [KeptLine] = []
    public internal(set) var frame = KeptFrame()
    /// By the number of the row in `lines`: what its value was when the file was saved. To look at; the list does not take them.
    public internal(set) var values: [Int: [UInt8]] = [:]

    /// - Parameter program: the one chosen now; nil: the one the list's own file names.
    /// - Parameter names: nil: those of the list's own file, untouched.
    public init(_ list: KeptList, program: KeptFileProgram? = nil, values: KeptFileValues = .none, names: OwnNames? = nil) {
        frame = list.frame
        if let names {
            frame.names = OwnNamesPart(names)
            frame.extra.fields["names"] = nil
        }
        if var program {
            if let old = frame.program { program.extra = program.extra.adding(old.extra) }
            frame.program = program
        }
        list.tree.walk { id, depth in
            guard let row = list[id] else { return true }
            if let data = row.data, values.takes(data.kind), case .bytes(let bytes)? = list.state(of: id) {
                // #3457: the neighbors of bits are nobody's value here.
                self.values[lines.count] = data.kind.own(bytes)
            }
            lines.append(KeptLine(depth: depth - 1, content: row))
            return true
        }
    }

    // MARK: Writing

    public func written(limits: KeptFileLimits = KeptFileLimits()) throws(KeptFileFault) -> [UInt8] {
        guard lines.count <= limits.list.rows else {
            throw KeptFileFault(spot: .file, reason: .tooManyRows(limit: limits.list.rows))
        }
        guard lines.allSatisfy({ $0.depth < limits.list.depth }) else {
            throw KeptFileFault(spot: .file, reason: .tooDeep(limit: limits.list.depth))
        }
        var fields = frame.extra.fields
        fields["format"] = .text(Self.format)
        let isPlain = lines.allSatisfy { $0.content.data.map { $0.path == nil && $0.kind.isNumber } ?? true }
        guard let types = OwnTypesWritten(lines, frame.types) else { throw KeptFileFault(spot: .file, reason: .tooManyTypes(limit: OwnTypesPart.limit)) }
        let hasTypes = !types.json.isEmpty || lines.contains { $0.content.data != nil && $0.content.extra.fields[Self.own] != nil }
        fields["version"] = .number(hasTypes ? "3" : isPlain ? "1" : "2")
        if !types.json.isEmpty { fields[Self.types] = .array(types.json) }
        fields["notes"] = .text(frame.notes)
        if let program = frame.program {
            var known = program.extra.fields
            known["name"] = .text(program.name)
            known["bundle"] = program.bundleID.map { .text($0) }
            fields["program"] = .object(known)
        }
        if !frame.names.isEmpty { fields["names"] = frame.names.json }
        var at = 0
        fields["rows"] = .array(rows(&at, 0, types))
        do { return try KeptJSONWriter.write(.object(fields), limits: limits) } catch {
            throw KeptFileFault(spot: .file, reason: error.reason)
        }
    }

    private func rows(_ at: inout Int, _ depth: Int, _ types: OwnTypesWritten) -> [KeptJSON] {
        var result: [KeptJSON] = []
        while at < lines.count, lines[at].depth >= depth {
            var fields = fields(at, types)
            at += 1
            let below = rows(&at, depth + 1, types)
            if !below.isEmpty { fields["rows"] = .array(below) }
            result.append(.object(fields))
        }
        return result
    }

    private func fields(_ at: Int, _ types: OwnTypesWritten) -> [String: KeptJSON] {
        let row = lines[at].content
        var fields = row.extra.fields
        fields["name"] = .text(row.name)
        fields["type"] = .text(row.data?.kind.word ?? "group")
        if let color = row.color { fields["color"] = .text(color.rawValue) }
        row.below.put(into: &fields)
        guard let data = row.data else { return fields }
        fields["place"] = .text(PlaceText.whole(data.place.withoutHome))
        if data.show != .usual { fields["show"] = .text(data.show.rawValue) }
        if !data.choices.isEmpty { fields["choices"] = .array(data.choices.map { .array([.text($0.value), .text($0.name)]) }) }
        switch data.kind {
        case .number: break
        case .ownType(let type): fields[Self.own] = types.ids[type].map { .text($0.uuidString) }
        case .text(_, let length, let isEnded): (fields["length"], fields["ended"]) = (.number("\(length.bytes)"), .bool(isEnded))
        case .bytes(let length): fields["length"] = .number("\(length.bytes)")
        case .bits(let bits): (fields["first"], fields["length"]) = (.number("\(bits.first)"), .number("\(bits.count)"))
        }
        if row.isInPanel { fields[Self.panel] = .bool(true) }
        if let path = data.path { fields["steps"] = .array(path.words.map { .text($0) }) }
        if let bytes = values[at] {
            // Of a text all bytes of the row too: what is no sign in it would be lost as text.
            let isShown = data.kind.isWrittenAsShown && fields[Self.own] == nil
            let text = isShown ? KeptValue.text(bytes, kind: data.kind, show: .usual, locale: KeptChoice.locale) : KeptValue.row(bytes)
            if let text { fields["value"] = .text(text) }
        }
        return fields
    }

    // MARK: Reading

    /// All or nothing.
    public init(reading bytes: [UInt8], limits: KeptFileLimits = KeptFileLimits()) throws(KeptFileFault) {
        func fault(_ reason: KeptFileFault.Reason) -> KeptFileFault { KeptFileFault(spot: .file, reason: reason) }
        guard bytes.count <= limits.bytes else { throw fault(.tooLarge(limit: limits.bytes)) }
        guard bytes.first(where: { !" \n\r\t".utf8.contains($0) }) == UInt8(ascii: "{") else { throw fault(.notOurs) }
        let all: KeptJSON
        do { all = try KeptJSONReader.read(bytes, limits: limits) } catch {
            throw KeptFileFault(spot: .line(bytes[..<error.at].count { $0 == 0x0A } + 1), reason: error.reason)
        }
        guard case .object(var fields) = all, fields.removeValue(forKey: "format") == .text(Self.format) else {
            throw fault(.notOurs)
        }
        guard let version = fields.removeValue(forKey: "version") else { throw fault(.missing(.version)) }
        guard case .number(let digits) = version, let number = Int(digits), number > 0 else { throw fault(.wrong(.version)) }
        guard number <= Self.version else { throw fault(.newer(version: number)) }
        guard let rows = fields.removeValue(forKey: "rows") else { throw fault(.missing(.rows)) }
        do throws(Stop) {
            frame.notes = try Self.text(&fields, .notes) ?? ""
            frame.program = try Self.program(&fields)
        } catch { throw fault(error.reason) }
        // Of an older file it is a field that nobody knows.
        let types = number < 3 ? nil : OwnTypesReading(fields.removeValue(forKey: Self.types) ?? .array([]))
        try read(rows, 0, limits.list, types?.types)
        if let types { frame.types = types.part(lines) }
        // Something else than a list stays what it was: a field nobody knows.
        if case .array(let names)? = fields["names"] {
            fields["names"] = nil
            frame.names = OwnNamesPart(reading: names)
        }
        frame.extra = KeptExtra(fields)
    }

    private struct Stop: Error {
        let reason: KeptFileFault.Reason
        init(_ reason: KeptFileFault.Reason) { self.reason = reason }
    }

    private mutating func read(_ rows: KeptJSON, _ depth: Int, _ limits: KeptLimits, _ types: [UUID: OwnType]?) throws(KeptFileFault) {
        guard case .array(let rows) = rows else {
            throw KeptFileFault(spot: lines.isEmpty ? .file : .row(lines.count), reason: .wrong(.rows))
        }
        for row in rows {
            let spot = KeptFileFault.Spot.row(lines.count + 1)
            var below: KeptJSON?
            do throws(Stop) {
                guard lines.count < limits.rows else { throw Stop(.tooManyRows(limit: limits.rows)) }
                guard depth < limits.depth else { throw Stop(.tooDeep(limit: limits.depth)) }
                guard case .object(var fields) = row else { throw Stop(.wrong(.rows)) }
                below = fields.removeValue(forKey: "rows")
                try read(&fields, depth, types)
            } catch { throw KeptFileFault(spot: spot, reason: error.reason) }
            if let below { try read(below, depth + 1, limits, types) }
        }
    }

    private mutating func read(_ fields: inout [String: KeptJSON], _ depth: Int, _ types: [UUID: OwnType]?) throws(Stop) {
        guard let name = try Self.text(&fields, .name) else { throw Stop(.missing(.name)) }
        guard let type = try Self.text(&fields, .type) else { throw Stop(.missing(.type)) }
        var row = KeptContent(name: name, data: nil)
        if type == "group" {
            for part in [KeptFileFault.Part.place, .show, .choices, .value, .length, .ended, .first, .steps] where fields[part.rawValue] != nil {
                throw Stop(.wrong(part))
            }
        } else {
            var kind = try Self.kind(type, &fields)
            let isOwn = types != nil && fields[Self.own] != nil
            // Without its type the row stays what it is in memory, and the field stays with it.
            if case .text(let id)? = fields[Self.own], let own = UUID(uuidString: id).flatMap({ types?[$0] }), kind == .number(own.type) {
                (kind, fields[Self.own]) = (.ownType(own), nil)
            }
            guard let place = try Self.text(&fields, .place) else { throw Stop(.missing(.place)) }
            var data: KeptData
            do throws(KeptText.Stop) { data = KeptData(place: try KeptText.place(place), kind: kind) } catch {
                guard case .address(let reason) = error.reason else { throw Stop(.wrong(.place)) }
                throw Stop(.address(reason))
            }
            if let show: KeptShow = try Self.word(&fields, .show) {
                // A number may say here what it cannot show: older lists did.
                guard kind.calculates || show.fits(kind) else { throw Stop(.wrong(.show)) }
                data.show = show
            }
            data.path = try Self.path(&fields)
            data.choices = try Self.choices(&fields)
            if let value = try Self.text(&fields, .value) {
                // Of a text, a row of bytes and an own type all its bytes.
                let all = kind.isWrittenAsShown && !isOwn ? kind : KeptLength(kind.size).map { .bytes($0) } ?? kind
                let bytes = try? KeptValue.bytes(value, kind: all, show: .usual, locale: KeptChoice.locale)
                guard let bytes, bytes.count == kind.size else { throw Stop(.wrong(.value)) }
                values[lines.count] = bytes
            }
            row.data = data
            // #3468: anything but a yes stays what it was, a field nobody knows.
            if fields[Self.panel] == .bool(true) { (row.isInPanel, fields[Self.panel]) = (true, nil) }
        }
        row.color = try Self.word(&fields, .color)
        row.below = KeptBelow(taking: &fields)
        row.extra = KeptExtra(fields)
        lines.append(KeptLine(depth: depth, content: row))
    }

    private static func kind(_ type: String, _ fields: inout [String: KeptJSON]) throws(Stop) -> KeptKind {
        let number = ValueType(rawValue: type), form = TextForm(rawValue: type)
        let isBits = type == KeptKind.bitsWord
        guard number != nil || form != nil || isBits || type == KeptKind.bytesWord else { throw Stop(.wrong(.type)) }
        if !isBits, fields["first"] != nil { throw Stop(.wrong(.first)) }
        if form == nil, fields["ended"] != nil { throw Stop(.wrong(.ended)) }
        if let number {
            guard fields["length"] == nil else { throw Stop(.wrong(.length)) }
            return .number(number)
        }
        guard let count = fields.removeValue(forKey: "length") else { throw Stop(.missing(.length)) }
        guard case .number(let digits) = count, let number = Int(digits) else { throw Stop(.wrong(.length)) }
        if isBits {
            guard let start = fields.removeValue(forKey: "first") else { throw Stop(.missing(.first)) }
            guard case .number(let digits) = start, let first = Int(digits), KeptBits(first: first, count: 1) != nil else { throw Stop(.wrong(.first)) }
            guard let bits = KeptBits(first: first, count: number) else { throw Stop(.wrong(.length)) }
            return .bits(bits)
        }
        guard let length = KeptLength(number) else { throw Stop(.wrong(.length)) }
        guard let form else { return .bytes(length) }
        guard let ended = fields.removeValue(forKey: "ended") else { throw Stop(.missing(.ended)) }
        guard case .bool(let isEnded) = ended else { throw Stop(.wrong(.ended)) }
        return .text(form, length, isEnded: isEnded)
    }

    private static func path(_ fields: inout [String: KeptJSON]) throws(Stop) -> KeptPath? {
        guard let value = fields.removeValue(forKey: "steps") else { return nil }
        guard case .array(let items) = value else { throw Stop(.wrong(.steps)) }
        let words = items.compactMap { if case .text(let word) = $0 { word } else { nil } }
        guard words.count == items.count, let path = KeptPath(words: words) else { throw Stop(.wrong(.steps)) }
        return path
    }

    /// Nil when it is not there.
    private static func text(_ fields: inout [String: KeptJSON], _ part: KeptFileFault.Part) throws(Stop) -> String? {
        guard let value = fields.removeValue(forKey: part.rawValue) else { return nil }
        guard case .text(let text) = value else { throw Stop(.wrong(part)) }
        return text
    }

    private static func word<T: RawRepresentable>(_ fields: inout [String: KeptJSON],
                                                  _ part: KeptFileFault.Part) throws(Stop) -> T? where T.RawValue == String {
        guard let text = try text(&fields, part) else { return nil }
        guard let word = T(rawValue: text) else { throw Stop(.wrong(part)) }
        return word
    }

    private static func choices(_ fields: inout [String: KeptJSON]) throws(Stop) -> [KeptChoice] {
        guard let all = fields.removeValue(forKey: "choices") else { return [] }
        guard case .array(let pairs) = all, pairs.count <= KeptChoice.limit else { throw Stop(.wrong(.choices)) }
        var result: [KeptChoice] = []
        for pair in pairs {
            guard case .array(let two) = pair, two.count == 2, case .text(let value)? = two.first, case .text(let name)? = two.last,
                  !value.isEmpty, !name.isEmpty else { throw Stop(.wrong(.choices)) }
            result.append(KeptChoice(value: value, name: name))
        }
        return result
    }

    private static func program(_ fields: inout [String: KeptJSON]) throws(Stop) -> KeptFileProgram? {
        guard let value = fields.removeValue(forKey: "program") else { return nil }
        guard case .object(var own) = value, let name = try text(&own, .name) else { throw Stop(.wrong(.program)) }
        let id = try text(&own, .bundle)
        var program = KeptFileProgram(name: name, bundleID: id)
        guard program.bundleID == id else { throw Stop(.wrong(.bundle)) }
        program.extra = KeptExtra(own)
        return program
    }
}

private extension KeptKind {
    /// Whether a file has the value as the list shows it. All others come as their bytes.
    var isWrittenAsShown: Bool {
        switch self {
        case .number, .bits: true
        case .text, .bytes, .ownType: false
        }
    }
}

extension KeptPlace {
    /// Without the way to a person's own folder, whose name is the person's: "/Users/example/Tools/a.dylib" is "Tools/a.dylib",
    /// which means the same library.
    var withoutHome: KeptPlace {
        guard case .library(.named(let name)) = base else { return self }
        let parts = name.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
        guard let users = parts.indices.last(where: { parts[$0].lowercased() == "users" && $0 + 2 < parts.count }) else { return self }
        let rest = parts[(users + 2)...].joined(separator: "/")
        return rest.isEmpty ? self : .library(.named(rest), offset, added: added)
    }
}

public extension KeptWords {
    /// Why a file was not opened; put what was tried in front.
    static func file(_ fault: KeptFileFault, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        let why = switch fault.reason {
        case .notOurs: "This is no saved list of Process Lab."
        case .damaged: "The file is damaged or not complete."
        case .twice: "The same thing is said twice."
        case .nested: "Too much lies one inside the other."
        case .tooLong: "There is more text here than a list can have."
        case .tooLarge(let limit): "The file is larger than \(number(limit / 1_000_000)) MB."
        case .newer(let version): "The list was saved by a newer Prosper, in version \(version) of the file."
        case .missing(let part): "\(name(part)) is missing."
        case .wrong(let part): "\(name(part)) is not written as it should be."
        case .tooManyRows(let limit): "A list can hold \(number(limit)) rows at most."
        case .tooManyTypes(let limit): "A list can have \(number(limit)) types of your own at most."
        case .tooDeep(let limit): "Rows can be nested \(number(limit)) deep at most."
        case .address(let reason): PlaceWords.refusal(reason, locale: locale)
        }
        return switch fault.spot {
        case .file: why
        case .line(let line): "Line \(number(line)): \(why)"
        case .row(let row): "Row \(number(row)): \(why)"
        }
    }

    private static func name(_ part: KeptFileFault.Part) -> String {
        switch part {
        case .format: "The mark of the file"
        case .version: "The version of the file"
        case .rows: "The list of rows"
        case .name: "The name"
        case .type: "The type"
        case .place: "The address"
        case .show: "The format of the value"
        case .color: "The color"
        case .choices: "The list of value names"
        case .value: "The saved value"
        case .notes: "The text of the notes"
        case .program: "The name of the program"
        case .bundle: "The bundle identifier of the program"
        case .length: "The length"
        case .ended: "The word about the zero at the end"
        case .first: "The first bit"
        case .steps: "The list of pointer steps"
        }
    }
}
