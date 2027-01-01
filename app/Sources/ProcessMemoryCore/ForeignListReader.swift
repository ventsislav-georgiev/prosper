import Foundation

/// Goes once through the file. A part that is not named here is counted as unknown and passed over with all that is in it.
struct ForeignListReader {
    /// The version of that format this was made for.
    static let version = 45

    /// What a row says once, as text; a second one is refused, as nobody can tell which one counts.
    private static let texts: Set<String> = [
        "ID", "Description", "GroupHeader", "Color", "ShowAsHex", "ShowAsHexadecimal", "ShowAsSigned", "DropDownList", "DropDownListLink",
        "VariableType", "Length", "Unicode", "CodePage", "ZeroTerminate", "ByteLength", "BitStart", "BitLength", "ShowAsBinary",
        "CustomType", "AssemblerScript", "Address",
    ]

    private struct Lines: Hashable {
        let name: String
        let kind: ValueType
        let show: KeptShow
    }

    private var xml: ForeignXML
    private let limits: ForeignListLimits
    private var list = ForeignList()
    /// The lists of choices as text: by row, and by the row's name for those that use the list of another row.
    private var ownChoices: [(row: Int, text: String)] = []
    private var links: [(row: Int, name: String)] = []
    /// #3529: the notes that are in `list.notes` already.
    private var known: Set<[UInt8]> = []

    static func read(_ bytes: [UInt8], limits: ForeignListLimits) throws(ForeignListFault) -> ForeignList {
        var reader = ForeignListReader(xml: try ForeignXML(bytes, limits: limits), limits: limits)
        let root = try reader.xml.root()
        guard root.name == "CheatTable" else { throw ForeignListFault(line: nil, reason: .notAList) }
        reader.list.summary.isNewer = (root["CheatEngineTableVersion"].flatMap { Int($0) } ?? 0) > Self.version
        try reader.parts()
        try reader.xml.end()
        reader.setChoices()
        reader.count()
        return reader.list
    }

    private init(xml: ForeignXML, limits: ForeignListLimits) { (self.xml, self.limits) = (xml, limits) }

    // MARK: Steps

    /// The next part inside of this one; nil at its end. The caller goes to the end of each.
    private mutating func inner() throws(ForeignListFault) -> ForeignXML.Tag? {
        if case .open(let tag) = try xml.piece() { tag } else { nil }
    }

    private mutating func skip() throws(ForeignListFault) {
        let keeps = xml.keepsText
        xml.keepsText = false
        var depth = 1
        while depth > 0 {
            if case .open = try xml.piece() { depth += 1 } else { depth -= 1 }
        }
        xml.keepsText = keeps
    }

    private mutating func skip(unknown tag: ForeignXML.Tag) throws(ForeignListFault) {
        list.summary.add(unknown: tag.name)
        try skip()
    }

    /// The text up to the end of this part, its line ends as ours.
    private mutating func text() throws(ForeignListFault) -> String {
        xml.text.removeAll(keepingCapacity: true)
        xml.keepsText = true
        while let tag = try inner() { try skip(unknown: tag) }
        xml.keepsText = false
        var bytes = xml.text
        if bytes.contains(0x0D) {
            bytes = bytes.indices.compactMap { at in
                guard bytes[at] == 0x0D else { return bytes[at] }
                return at + 1 < bytes.count && bytes[at + 1] == 0x0A ? nil : 0x0A
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Counts the parts of this name and passes over them; nil: whatever their name is.
    private mutating func count(_ part: ForeignPart, _ name: String?) throws(ForeignListFault) {
        while let tag = try inner() {
            if name == nil || tag.name == name {
                list.summary.add(part)
                try skip()
            } else {
                try skip(unknown: tag)
            }
        }
    }

    // MARK: Parts

    private mutating func parts() throws(ForeignListFault) {
        while let tag = try inner() {
            switch tag.name {
            case "CheatEntries": try rows(0)
            case "Comments":
                try add(note: try text())
            case "LuaScript": try tableScript()
            case "Files": try count(.file, nil)
            case "Forms": try count(.form, nil)
            case "CheatCodes": try count(.code, "CodeEntry")
            case "UserdefinedSymbols": try count(.ownName, "SymbolEntry")
            case "Structures": try count(.structure, "Structure")
            case "DisassemblerComments": try count(.comment, "DisassemblerComment")
            case "Signature":
                list.summary.add(.signature)
                try skip()
            default: try skip(unknown: tag)
            }
        }
    }

    /// As `KeptFrame.joined` does it: an empty line between, and no note twice. But that one looks through all the notes each time,
    /// and a file can have millions of these parts.
    private mutating func add(note: String) throws(ForeignListFault) {
        guard !note.allSatisfy(\.isWhitespace) else { return }
        let bytes = Array(note.utf8), gap = list.notes.isEmpty ? "" : "\n\n"
        guard !known.contains(bytes) else { return }
        guard list.notes.utf8.count + gap.utf8.count + bytes.count <= limits.text else { throw xml.fault(.tooLong(limit: limits.text)) }
        list.notes += gap
        list.notes += note
        known.insert(bytes)
        // One that stands between empty lines of another is there too.
        var start = 0, at = 0
        while at + 1 < bytes.count {
            guard bytes[at] == 0x0A, bytes[at + 1] == 0x0A else { at += 1; continue }
            known.insert(Array(bytes[start..<at]))
            (start, at) = (at + 2, at + 2)
        }
        if start > 0 { known.insert(Array(bytes[start...])) }
    }

    /// One text, or several with a name each.
    private mutating func tableScript() throws(ForeignListFault) {
        xml.text.removeAll(keepingCapacity: true)
        xml.keepsText = true
        var whole: [UInt8] = []
        while let tag = try inner() {
            guard tag.name == "LuaScriptEntry" else {
                try skip(unknown: tag)
                continue
            }
            whole += xml.text
            keepScript(nil, tag["Name"] ?? "", try text())
            xml.text.removeAll(keepingCapacity: true)
            xml.keepsText = true
        }
        whole += xml.text
        xml.keepsText = false
        keepScript(nil, "", String(decoding: whole, as: UTF8.self))
    }

    private mutating func keepScript(_ row: Int?, _ title: String, _ text: String) {
        guard !text.allSatisfy(\.isWhitespace) else { return }
        list.scripts.append(ForeignText(row: row, title: title, text: text))
        list.summary.add(row == nil ? .tableScript : .script)
    }

    // MARK: Rows

    private mutating func rows(_ depth: Int) throws(ForeignListFault) {
        while let tag = try inner() {
            if tag.name == "CheatEntry" { try row(depth) } else { try skip(unknown: tag) }
        }
    }

    private mutating func row(_ depth: Int) throws(ForeignListFault) {
        guard list.rows.count < limits.rows else { throw xml.fault(.tooManyRows(limit: limits.rows)) }
        guard depth < limits.depth else { throw xml.fault(.tooDeep(limit: limits.depth)) }
        let at = list.rows.count
        // Before those inside of it; what it is follows at its end.
        list.rows.append(ForeignRow(depth: depth))
        var fields: [String: String] = [:], steps: [String]?
        while let tag = try inner() {
            switch tag.name {
            case let name where Self.texts.contains(name):
                guard fields[name] == nil else { throw xml.fault(.twice) }
                list.summary.add(.option, tag.attributes.count)
                fields[name] = try text()
            case "Offsets":
                guard steps == nil else { throw xml.fault(.twice) }
                steps = try self.steps()
            case "CheatEntries": try rows(depth + 1)
            case "Hotkeys": try keys(at)
            case "Options":
                options(at, tag)
                try skip()
            case "LastState":
                list.summary.add(.savedValue)
                try skip()
            default: try skip(unknown: tag)
            }
        }
        fill(at, fields, steps)
    }

    /// #3508: those that our list has too; the others are counted. One that says it is off does nothing there either.
    private mutating func options(_ at: Int, _ tag: ForeignXML.Tag) {
        for (name, value) in tag.attributes {
            guard let option = Self.below[name] else {
                list.summary.add(.option)
                continue
            }
            if value == "1" { list.rows[at].below.formUnion(option) }
        }
    }
    /// By the names and the "1" of their file. The last one is how older files say the first two.
    private static let below: [String: KeptBelow] = [
        "moActivateChildrenAsWell": .holds, "moDeactivateChildrenAsWell": .letsGo, "moRecursiveSetValue": .changes, "moHideChildren": .hides,
        "moBindActivation": [.holds, .letsGo],
    ]

    private mutating func fill(_ at: Int, _ fields: [String: String], _ steps: [String]?) {
        func isOn(_ name: String) -> Bool { fields[name]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" }
        var row = list.rows[at]
        row.name = Self.name(fields["Description"] ?? "")
        row.rgb = fields["Color"].flatMap { ForeignColor.rgb($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        row.kind = isOn("GroupHeader") ? .group : Self.kind(fields, isOn)
        if isOn("ShowAsHex") || isOn("ShowAsHexadecimal") { row.show = .hex } else if isOn("ShowAsBinary") { row.show = .binary }
        row.place = switch row.kind {
        case .group, .script: .none
        default: place(fields["Address"] ?? "", steps)
        }
        list.rows[at] = row
        if let script = fields["AssemblerScript"] { keepScript(at, row.name, script) }
        if let choices = fields["DropDownList"], !choices.allSatisfy(\.isWhitespace) { ownChoices.append((at, choices)) }
        if let link = fields["DropDownListLink"], !link.isEmpty { links.append((at, Self.name(link))) }
    }

    /// Their names stand in quotes of their own.
    private static func name(_ text: String) -> String {
        text.utf8.count >= 2 && text.utf8.first == 0x22 && text.utf8.last == 0x22
            ? String(text.unicodeScalars.dropFirst().dropLast()) : text
    }

    private static func kind(_ fields: [String: String], _ isOn: (String) -> Bool) -> ForeignKind {
        func number(_ name: String) -> Int? {
            fields[name].flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 >= 0 ? $0 : nil }
        }
        // Without a word about it their general setting counts, which the file does not name; without a sign is our guess.
        let isSigned = isOn("ShowAsSigned")
        return switch (fields["VariableType"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "byte": .number(isSigned ? .int8 : .uint8)
        case "2 bytes": .number(isSigned ? .int16 : .uint16)
        case "4 bytes": .number(isSigned ? .int32 : .uint32)
        case "8 bytes": .number(isSigned ? .int64 : .uint64)
        case "float": .number(.float)
        case "double": .number(.double)
        case "string": .text(length: number("Length"), isWide: isOn("Unicode"), isEnded: isOn("ZeroTerminate"), hasCodePage: isOn("CodePage"))
        case "unicode string": .text(length: number("Length"), isWide: true, isEnded: isOn("ZeroTerminate"), hasCodePage: isOn("CodePage"))
        case "array of byte": .bytes(length: number("ByteLength"))
        case "binary": .bits(start: number("BitStart"), length: number("BitLength"))
        case "pointer": .address
        case "custom": .custom(fields["CustomType"] ?? "")
        case "all": .every
        case "grouped": .grouped
        case "auto assembler script": .script
        default: .unknown
        }
    }

    /// One word that is none makes the whole address none.
    private func place(_ address: String, _ steps: [String]?) -> ForeignPlace {
        guard !address.allSatisfy(\.isWhitespace) else { return .missing }
        guard let base = ForeignAddress.place(address) else { return .holdsScript }
        guard let steps, !steps.isEmpty else { return .at(base) }
        let known = steps.compactMap(ForeignAddress.step)
        guard known.count == steps.count else { return .holdsScript }
        // The file has the step nearest to the value first. NOT PROVEN with a file of that program.
        return .pointer(base, steps: known.reversed())
    }

    private mutating func steps() throws(ForeignListFault) -> [String] {
        var result: [String] = []
        while let tag = try inner() {
            guard tag.name == "Offset" else {
                try skip(unknown: tag)
                continue
            }
            guard result.count < limits.steps else { throw xml.fault(.tooManyParts(limit: limits.steps)) }
            list.summary.add(.option, tag.attributes.count)
            result.append(try text())
        }
        return result
    }

    private mutating func keys(_ row: Int) throws(ForeignListFault) {
        while let tag = try inner() {
            guard tag.name == "Hotkey" else {
                try skip(unknown: tag)
                continue
            }
            var words: [String] = [], title = ""
            while let tag = try inner() {
                switch tag.name {
                case "Keys":
                    while let tag = try inner() {
                        if tag.name == "Key" { words.append(ForeignKey.word(try text())) } else { try skip(unknown: tag) }
                    }
                case "Description": title = Self.name(try text())
                case "ActivateSound", "DeactivateSound":
                    // Its name is not kept: over there it ends up in a line of script.
                    list.summary.add(.sound)
                    try skip()
                case "Action", "Value", "ID": try skip()
                default: try skip(unknown: tag)
                }
            }
            list.keys.append(ForeignKeys(row: row, keys: words, title: title))
            list.summary.add(.keys)
        }
    }

    // MARK: At the end

    /// "0:Dead" on each line. Of two rows with one name the later one's list is meant.
    private mutating func setChoices() {
        var byName: [String: String] = [:], known: [Lines: [KeptChoice]] = [:]
        for own in ownChoices { byName[list.rows[own.row].name] = own.text }
        for own in ownChoices { list.rows[own.row].choices = choices(own.text, list.rows[own.row]) }
        for link in links {
            guard case .number(let kind) = list.rows[link.row].kind, let text = byName[link.name] else {
                list.summary.add(.choice)
                continue
            }
            let lines = Lines(name: link.name, kind: kind, show: list.rows[link.row].show)
            let found = known[lines] ?? choices(text, list.rows[link.row])
            known[lines] = found
            list.rows[link.row].choices = found
        }
    }

    /// Those that stand for a value of the row's type; the others are counted.
    private mutating func choices(_ text: String, _ row: ForeignRow) -> [KeptChoice] {
        var result: [KeptChoice] = [], values: Set<[UInt8]> = []
        for line in text.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if case .number(let kind) = row.kind, parts.count == 2, let value = parts.first, let name = parts.last, !name.isEmpty,
               result.count < KeptChoice.limit,
               let bytes = try? KeptValue.bytes(value, kind: kind, show: row.show, locale: KeptChoice.locale),
               values.insert(bytes).inserted {
                result.append(KeptChoice(value: value, name: name))
            } else {
                list.summary.add(.choice)
            }
        }
        return result
    }

    private mutating func count() {
        list.summary.rows = list.rows.count
        for row in list.rows {
            if row.kind == .group { list.summary.groups += 1 }
            if row.content.data != nil { list.summary.whole += 1 }
            for mark in row.marks { list.summary.marks[mark, default: 0] += 1 }
        }
    }
}
