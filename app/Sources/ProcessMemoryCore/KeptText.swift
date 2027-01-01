import Foundation

/// A row and how far it stands to the right; 0 for the topmost.
public struct KeptLine: Equatable, Sendable {
    public let depth: Int
    public let content: KeptContent
    public init(depth: Int, content: KeptContent) { (self.depth, self.content) = (depth, content) }
}

public struct KeptTextFault: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case noRows, tooLong, otherVersion
        case tooManyRows(limit: Int)
        case indent, name, quote, missing
        case address(PlaceRefusal.Reason)
        case kind, word, twice, choice
        /// #3568: what a row says of a type of one's own.
        case ownType
        /// #3590: of those, as `KeptRefusal` has it.
        case tooManyTypes(limit: Int)
        /// Of a text or a row of bytes.
        case length
        /// #3457: the first bit or how many.
        case bits
        case steps
    }

    /// 1 for the first line of the text; nil when it is about all of it.
    public let line: Int?
    public let reason: Reason
}

/// #3377: rows as text that a person can read, and back:
///
///     Process Lab rows, version 1
///     "Player"; group; red
///       "Health"; program+1A20; int32; hex; blue; "0" = "Dead", "100" = "Full"
///
/// A text is "utf8 32" or "utf16 64 ended", a row of bytes "bytes 16", each with its length in bytes; bits are "bits 3 12", the
/// first bit and how many; an own type stands behind the one in memory, with its id, name, formula and the typed way back:
/// int32; own 0F1E... turned "Health" "value / 8"; a pointer row has its steps
/// behind the type: "pointer +F0 -8"; "below hold letgo value hide" is what a row hands on to those below it. Two blanks to the right for each row above. In quotes, `\"`, `\\` and `\u{...}` stand for signs that would not be seen or
/// would end the text. No value is in it: only the name, the address, the type and how the row looks.
public enum KeptText {
    public static let title = "Process Lab rows, version "
    static let version = "1"
    static let lengthLimit = 8_000_000
    private static let pointer = "pointer", ended = "ended", turned = "turned"

    private static func words(_ kind: KeptKind) -> String {
        switch kind {
        case .number: kind.word
        case .text(_, let length, let isEnded): "\(kind.word) \(length.bytes)" + (isEnded ? " \(ended)" : "")
        case .bytes(let length): "\(kind.word) \(length.bytes)"
        case .bits(let bits): "\(kind.word) \(bits.first) \(bits.count)"
        case .ownType(let type):
            "\(kind.word); " + ([KeptFile.own, type.id.uuidString] + (type.isTurned ? [turned] : [])
                + [type.name, type.formula, type.isBackWorkedOut ? nil : type.back].compactMap { $0.map(quoted) }).joined(separator: " ")
        }
    }

    private static func kind(_ text: String) throws(Stop) -> KeptKind {
        if let type = ValueType(rawValue: text) { return .number(type) }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init), form = words.first.flatMap(TextForm.init)
        if words.first == KeptKind.bitsWord {
            let numbers = words.dropFirst().compactMap { Int($0) }
            guard words.count == 3, let first = numbers.first, let count = numbers.last, numbers.count == 2,
                  let bits = KeptBits(first: first, count: count) else { throw Stop(.bits) }
            return .bits(bits)
        }
        guard let first = words.first, form != nil || first == KeptKind.bytesWord else { throw Stop(.kind) }
        guard words.count > 1, let length = Int(words[1]).flatMap(KeptLength.init) else { throw Stop(.length) }
        let isEnded = form != nil && words.last == ended
        guard words.count == (isEnded ? 3 : 2) else { throw Stop(.kind) }
        return form.map { .text($0, length, isEnded: isEnded) } ?? .bytes(length)
    }

    public static func write(_ lines: [KeptLine]) -> String {
        ([title + version] + lines.map { line -> String in
            let row = line.content
            var parts = [quoted(row.name)]
            if let data = row.data {
                let place = PlaceText.whole(data.place)
                let isPlain = place != "group" && !place.unicodeScalars.contains { "\";\\".unicodeScalars.contains($0) || isHidden($0) }
                parts += [isPlain ? place : quoted(place), words(data.kind)]
                if let path = data.path { parts.append(([pointer] + path.words).joined(separator: " ")) }
                if data.show != .usual { parts.append(data.show.rawValue) }
            } else {
                parts.append("group")
            }
            if let color = row.color { parts.append(color.rawValue) }
            if !row.below.isEmpty { parts.append(([KeptBelow.field] + row.below.words).joined(separator: " ")) }
            if let choices = row.data?.choices, !choices.isEmpty {
                parts.append(choices.map { "\(quoted($0.value)) = \(quoted($0.name))" }.joined(separator: ", "))
            }
            return String(repeating: "  ", count: line.depth) + parts.joined(separator: "; ")
        }).joined(separator: "\n") + "\n"
    }

    /// All rows or none.
    public static func read(_ text: String, limits: KeptLimits = KeptLimits()) throws(KeptTextFault) -> [KeptLine] { try read(text, limits: limits, types: TypesRead()) }

    static func read(_ text: String, limits: KeptLimits, types: TypesRead) throws(KeptTextFault) -> [KeptLine] {
        guard text.utf8.count <= lengthLimit else { throw KeptTextFault(line: nil, reason: .tooLong) }
        let all = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated()
            .filter { !$0.element.allSatisfy(\.isWhitespace) }
        guard let first = all.first else { throw KeptTextFault(line: nil, reason: .noRows) }
        let head = first.element.trimmingCharacters(in: .whitespaces)
        guard head.hasPrefix(title) else { throw KeptTextFault(line: nil, reason: .noRows) }
        guard head == title + version else { throw KeptTextFault(line: first.offset + 1, reason: .otherVersion) }
        guard all.count > 1 else { throw KeptTextFault(line: nil, reason: .noRows) }
        guard all.count - 1 <= limits.rows else { throw KeptTextFault(line: nil, reason: .tooManyRows(limit: limits.rows)) }
        var result: [KeptLine] = []
        for (at, line) in all.dropFirst() {
            do throws(Stop) {
                let blanks = line.prefix { $0 == " " }.count
                guard blanks % 2 == 0, blanks / 2 <= (result.last?.depth ?? -1) + 1 else { throw Stop(.indent) }
                var reader = LineReader(line.dropFirst(blanks), types)
                result.append(KeptLine(depth: blanks / 2, content: try reader.row()))
            } catch { throw KeptTextFault(line: at + 1, reason: error.reason) }
        }
        return result
    }

    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            if scalar == "\"" || scalar == "\\" {
                out += "\\" + String(scalar)
            } else if isHidden(scalar) {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// Signs without a picture. The one that joins the parts of an emoji stays.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        case .format: scalar.value != 0x200D
        default: false
        }
    }

    struct Stop: Error {
        let reason: KeptTextFault.Reason
        init(_ reason: KeptTextFault.Reason) { self.reason = reason }
    }

    /// #3590: the types of one text, each read once: a formula takes longer than all the rest of its row.
    final class TypesRead: PointerMapPrivate {
        struct Words: Hashable, PointerMapPrivate {
            let id: UUID, type: ValueType, isTurned: Bool, texts: [String]
        }
        private var known: [Words: OwnType] = [:], all: Set<OwnType> = []
        /// How many were made out of their words.
        private(set) var made = 0

        func type(_ words: Words) throws(Stop) -> OwnType {
            if let type = known[words] { return type }
            let type: OwnType, texts = words.texts
            guard texts.count >= 2 else { throw Stop(.ownType) }
            do throws(OwnTypeFault) {
                type = try OwnType(id: words.id, name: texts[0], type: words.type, isTurned: words.isTurned, formula: texts[1], back: texts.count == 3 ? texts[2] : nil)
            } catch { throw Stop(.ownType) }
            made += 1
            all.insert(type)
            guard all.count <= OwnTypesPart.limit else { throw Stop(.tooManyTypes(limit: OwnTypesPart.limit)) }
            known[words] = type
            return type
        }
    }

    private struct LineReader {
        private let scalars: [Unicode.Scalar], types: TypesRead
        private var at = 0

        init(_ line: Substring, _ types: TypesRead) { (scalars, self.types) = (Array(line.unicodeScalars), types) }

        private var next: Unicode.Scalar? { at < scalars.count ? scalars[at] : nil }

        private mutating func skipBlanks() { while let next, next.properties.isWhitespace { at += 1 } }

        /// Passes over this sign and the blanks around it.
        private mutating func take(_ sign: Unicode.Scalar) -> Bool {
            skipBlanks()
            guard next == sign else { return false }
            at += 1
            skipBlanks()
            return true
        }

        mutating func row() throws(Stop) -> KeptContent {
            guard next == "\"" else { throw Stop(.name) }
            var row = KeptContent(name: try quoted(), data: nil)
            guard take(";") else { throw Stop(.missing) }
            if next == "\"" {
                row.data = try data(place: try quoted())
            } else {
                let word = bare()
                if word != "group" { row.data = try data(place: word) }
            }
            var hasShow = false, hasBelow = false
            while true {
                skipBlanks()
                guard next != nil else { return row }
                guard take(";") else { throw Stop(.word) }
                if next == "\"" {
                    guard row.data != nil else { throw Stop(.word) }
                    guard row.data?.choices.isEmpty == true else { throw Stop(.twice) }
                    row.data?.choices = try choices()
                    continue
                }
                if takeOwn() {
                    // Before the look, which a row of such a type does not have.
                    guard case .number(let type)? = row.data?.kind, !hasShow else { throw Stop(.ownType) }
                    row.data?.kind = .ownType(try own(type))
                    continue
                }
                let word = bare(), words = word.split(whereSeparator: \.isWhitespace).map(String.init)
                if words.first == KeptText.pointer, row.data != nil {
                    guard row.data?.path == nil else { throw Stop(.twice) }
                    guard let path = KeptPath(words: Array(words.dropFirst())) else { throw Stop(.steps) }
                    row.data?.path = path
                } else if words.first == KeptBelow.field {
                    // #3508: a word that is not known here means nothing, as in a file.
                    guard !hasBelow else { throw Stop(.twice) }
                    (hasBelow, row.below) = (true, KeptBelow(words: Array(words.dropFirst())))
                } else if let color = KeptColor(rawValue: word) {
                    guard row.color == nil else { throw Stop(.twice) }
                    row.color = color
                } else if let show = KeptShow(rawValue: word), let kind = row.data?.kind, show.fits(kind) {
                    guard !hasShow else { throw Stop(.twice) }
                    hasShow = true
                    row.data?.show = show
                } else {
                    throw Stop(.word)
                }
            }
        }

        private mutating func data(place text: String) throws(Stop) -> KeptData {
            let place = try KeptText.place(text)
            guard take(";") else { throw Stop(.missing) }
            return KeptData(place: place, kind: try KeptText.kind(bare()))
        }

        /// #3568: the word "own" with a blank behind it.
        private mutating func takeOwn() -> Bool {
            let word = Array(KeptFile.own.unicodeScalars), end = at + word.count
            guard end < scalars.count, scalars[at..<end].elementsEqual(word), scalars[end].properties.isWhitespace else { return false }
            at = end
            return true
        }

        private mutating func own(_ type: ValueType) throws(Stop) -> OwnType {
            func isBare(_ scalar: Unicode.Scalar) -> Bool { scalar != ";" && scalar != "\"" && !scalar.properties.isWhitespace }
            var words: [String] = [], texts: [String] = []
            while true {
                skipBlanks()
                guard let next, next != ";" else { break }
                if next == "\"" {
                    guard texts.count < 3 else { throw Stop(.ownType) }
                    texts.append(try quoted())
                } else {
                    guard texts.isEmpty, words.count < 2 else { throw Stop(.ownType) }
                    let end = scalars[at...].firstIndex { !isBare($0) } ?? scalars.count
                    words.append(String(String.UnicodeScalarView(scalars[at..<end])))
                    at = end
                }
            }
            guard let id = words.first.flatMap(UUID.init(uuidString:)), words.count == 1 || words.last == KeptText.turned, texts.count >= 2 else { throw Stop(.ownType) }
            return try types.type(.init(id: id, type: type, isTurned: words.count == 2, texts: texts))
        }

        private mutating func choices() throws(Stop) -> [KeptChoice] {
            var result: [KeptChoice] = []
            repeat {
                guard result.count < KeptChoice.limit, next == "\"" else { throw Stop(.choice) }
                let value = try quoted()
                guard take("="), next == "\"" else { throw Stop(.choice) }
                let name = try quoted()
                guard !value.isEmpty, !name.isEmpty else { throw Stop(.choice) }
                result.append(KeptChoice(value: value, name: name))
            } while take(",")
            return result
        }

        private mutating func bare() -> String {
            var word = String.UnicodeScalarView()
            while let next, next != ";" {
                word.append(next)
                at += 1
            }
            return String(word).trimmingCharacters(in: .whitespaces)
        }

        private mutating func quoted() throws(Stop) -> String {
            var text = String.UnicodeScalarView()
            at += 1
            while let sign = next {
                at += 1
                if sign == "\"" { return String(text) }
                guard sign == "\\" else {
                    text.append(sign)
                    continue
                }
                guard let kind = next else { break }
                at += 1
                switch kind {
                case "\"", "\\": text.append(kind)
                case "u":
                    guard next == "{", let end = scalars[at...].firstIndex(of: "}"), (2...7).contains(end - at),
                          let code = UInt32(String(String.UnicodeScalarView(scalars[(at + 1)..<end])), radix: 16),
                          let scalar = Unicode.Scalar(code) else { throw Stop(.quote) }
                    text.append(scalar)
                    at = end + 1
                default: throw Stop(.quote)
                }
            }
            throw Stop(.quote)
        }
    }

    /// The program need not run here, so the name of a library is taken as it stands.
    static func place(_ text: String) throws(Stop) -> KeptPlace {
        do throws(PlaceRefusal) {
            return try PlaceReader(libraries: nil).read(text).place
        } catch {
            guard error.reason == .unknownName || error.reason == .notHere,
                  let range = Range(NSRange(error.range), in: text) else { throw Stop(.address(error.reason)) }
            var name = String(text[range])
            if name.count > 1, name.hasPrefix("\""), name.hasSuffix("\"") {
                name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
            }
            do throws(PlaceRefusal) {
                return try PlaceReader(libraries: nil, known: [.named(name)]).read(text).place
            } catch { throw Stop(.address(error.reason)) }
        }
    }
}

public extension KeptWords {
    /// Why nothing was pasted. Carries nothing of the text.
    static func paste(_ fault: KeptTextFault, locale: Locale) -> String {
        let why = switch fault.reason {
        case .noRows: "The clipboard holds no rows of Process Lab."
        case .tooLong: "The text is too long."
        case .otherVersion: "These rows come from another version of Prosper."
        case .tooManyRows(let limit): "The list can hold \(limit.formatted(.number.locale(locale))) rows at most."
        case .indent: "The row begins too far to the right, or with an odd number of blanks."
        case .name: "The row does not begin with a name in quotes."
        case .quote: "A text in quotes does not end, or has a \\ that means nothing."
        case .missing: "The address or the type is missing."
        case .address(let reason): PlaceWords.refusal(reason, locale: locale)
        case .kind: "There is no type with this name."
        case .length: "The length of a text or a row of bytes goes from 1 to \(KeptLength.limit.formatted(.number.locale(locale))) bytes."
        case .bits: "Bits are written as bits 3 12: the first bit, from 0 to 7, then how many, from 1 to \(ScanBits.most)."
        case .steps: "A pointer has 1 to \(KeptPath.limit) steps, as in pointer +F0 -8."
        case .word: "There is a word here that means nothing."
        case .twice: "The same thing is said twice."
        case .ownType: "The type of your own is not written as it should be."
        case .tooManyTypes(let limit): types(limit, locale)
        case .choice: "The names for values are not written as \"1\" = \"On\"."
        }
        return "Nothing was pasted. " + (fault.line.map { "Line \($0.formatted(.number.locale(locale))): " } ?? "") + why
    }
}
