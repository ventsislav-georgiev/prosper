import Foundation

/// #3399: goes through an XML text part by part. Foundation's parser does not say that a text has a document type (its delegate
/// has no call for it), so that one could not be refused there; here nothing is declared, loaded or multiplied, because
/// there is no code for it: of the signs with a name only XML's own five are known.
struct ForeignXML {
    struct Tag {
        let name: String
        let attributes: [(name: String, value: String)]

        subscript(name: String) -> String? { attributes.first { $0.name == name }?.value }
    }

    enum Piece {
        case open(Tag)
        case close
    }

    static let nameLimit = 200

    /// The text passed since it was emptied last, when it is kept.
    var text: [UInt8] = []
    var keepsText = false

    private let bytes: [UInt8]
    private let limits: ForeignListLimits
    private var at = 0
    /// The parts that are not closed yet.
    private var open: [String] = []
    private var closesNow = false
    private var parts = 0

    init(_ file: [UInt8], limits: ForeignListLimits) throws(ForeignListFault) {
        guard file.count <= limits.bytes else { throw ForeignListFault(line: nil, reason: .tooLarge(limit: limits.bytes)) }
        let (bytes, isWide) = try Self.plain(file)
        (self.bytes, self.limits) = (bytes, limits)
        skipBlanks()
        guard next == UInt8(ascii: "<") else { throw ForeignListFault(line: nil, reason: .notReadable) }
        guard isHere("<?xml"), at + 5 < bytes.count, Self.isBlank(bytes[at + 5]) else { return }
        at += 5
        let said = try attributes().first { $0.name == "encoding" }?.value.lowercased()
        guard isHere("?>") else { throw fault() }
        at += 2
        let known = isWide ? ["utf-16", "utf-16le", "utf-16be"] : ["utf-8", "utf8"]
        guard said.map(known.contains) ?? true else { throw ForeignListFault(line: 1, reason: .encoding) }
    }

    func fault(_ reason: ForeignListFault.Reason = .damaged) -> ForeignListFault {
        ForeignListFault(line: bytes[..<min(at, bytes.count)].count { $0 == 0x0A } + 1, reason: reason)
    }

    // MARK: Encoding

    /// As UTF-8, all of it checked.
    private static func plain(_ file: [UInt8]) throws(ForeignListFault) -> (bytes: [UInt8], isWide: Bool) {
        let wrong = ForeignListFault(line: nil, reason: .encoding)
        if file.starts(with: [0xFF, 0xFE, 0, 0]) || file.starts(with: [0, 0, 0xFE, 0xFF]) { throw wrong }
        let hasWideMark = file.starts(with: [0xFF, 0xFE]) || file.starts(with: [0xFE, 0xFF])
        if hasWideMark || file.starts(with: [0x3C, 0]) || file.starts(with: [0, 0x3C]) {
            let high = file.starts(with: [0xFE, 0xFF]) || file.first == 0 ? 0 : 1
            guard file.count.isMultiple(of: 2) else { throw ForeignListFault(line: nil, reason: .damaged) }
            let units = stride(from: hasWideMark ? 2 : 0, to: file.count, by: 2).map {
                UInt16(file[$0 + high]) << 8 | UInt16(file[$0 + 1 - high])
            }
            guard let text = String(validating: units, as: UTF16.self) else { throw wrong }
            return (Array(text.utf8), true)
        }
        let bytes = file.starts(with: [0xEF, 0xBB, 0xBF]) ? Array(file.dropFirst(3)) : file
        guard bytes.first(where: { !isBlank($0) }) == UInt8(ascii: "<") else {
            throw ForeignListFault(line: nil, reason: .notReadable)
        }
        guard String(validating: bytes, as: UTF8.self) != nil else { throw wrong }
        return (bytes, false)
    }

    // MARK: Parts

    /// The outermost part.
    mutating func root() throws(ForeignListFault) -> Tag {
        try skipOutside()
        guard next == UInt8(ascii: "<") else { throw fault() }
        return try tag()
    }

    /// Only blanks and remarks may stand behind the outermost part.
    mutating func end() throws(ForeignListFault) {
        try skipOutside()
        guard at == bytes.count else { throw fault(.afterEnd) }
    }

    private mutating func skipOutside() throws(ForeignListFault) {
        skipBlanks()
        while try skipRemark() { skipBlanks() }
    }

    /// The next part that begins, or the end of the one we are in.
    mutating func piece() throws(ForeignListFault) -> Piece {
        if closesNow {
            closesNow = false
            open.removeLast()
            return .close
        }
        while let byte = next {
            if byte == UInt8(ascii: "&") {
                let sign = try reference()
                try keep(Array(String(sign).utf8)[...])
            } else if byte != UInt8(ascii: "<") {
                let start = at
                while at < bytes.count, bytes[at] != UInt8(ascii: "<"), bytes[at] != UInt8(ascii: "&") {
                    guard Self.isAllowed(bytes[at]) else { throw fault() }
                    at += 1
                }
                try keep(bytes[start..<at])
            } else if isHere("<![CDATA[") {
                at += 9
                let start = at
                try skip(past: "]]>")
                guard bytes[start..<at].allSatisfy(Self.isAllowed) else { throw fault() }
                try keep(bytes[start..<(at - 3)])
            } else if isHere("</") {
                at += 2
                guard try name() == open.last else { throw fault() }
                skipBlanks()
                guard next == UInt8(ascii: ">") else { throw fault() }
                at += 1
                open.removeLast()
                return .close
            } else if try !skipRemark() {
                return .open(try tag())
            }
        }
        throw fault()
    }

    /// Passes over a remark or a word to some program. What declares something is refused.
    private mutating func skipRemark() throws(ForeignListFault) -> Bool {
        if isHere("<!--") {
            at += 4
            try skip(past: "-->")
        } else if isHere("<?") {
            try skip(past: "?>")
        } else if isHere("<!") {
            // Or one of the two others, cut off.
            let isCut = ["<!--", "<![CDATA["].contains { $0.utf8.starts(with: bytes[at...]) }
            throw fault(isCut ? .damaged : .declares)
        } else {
            return false
        }
        return true
    }

    private mutating func tag() throws(ForeignListFault) -> Tag {
        parts += 1
        guard parts <= limits.parts else { throw fault(.tooManyParts(limit: limits.parts)) }
        guard open.count < limits.nesting else { throw fault(.nested(limit: limits.nesting)) }
        at += 1
        let tag = Tag(name: try name(), attributes: try attributes())
        closesNow = next == UInt8(ascii: "/")
        if closesNow { at += 1 }
        guard next == UInt8(ascii: ">") else { throw fault() }
        at += 1
        open.append(tag.name)
        return tag
    }

    private mutating func attributes() throws(ForeignListFault) -> [(name: String, value: String)] {
        var result: [(name: String, value: String)] = []
        while true {
            skipBlanks()
            guard let next else { throw fault() }
            if ">/?".utf8.contains(next) { return result }
            guard result.count < limits.attributes else { throw fault(.tooManyAttributes(limit: limits.attributes)) }
            let name = try name()
            guard !result.contains(where: { $0.name == name }) else { throw fault(.twice) }
            skipBlanks()
            guard self.next == UInt8(ascii: "=") else { throw fault() }
            at += 1
            skipBlanks()
            result.append((name, try quoted()))
        }
    }

    private mutating func quoted() throws(ForeignListFault) -> String {
        guard let quote = next, quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { throw fault() }
        at += 1
        var out: [UInt8] = []
        while let byte = next, byte != quote {
            guard out.count < limits.text else { throw fault(.tooLong(limit: limits.text)) }
            guard byte != UInt8(ascii: "<"), Self.isAllowed(byte) else { throw fault() }
            if byte == UInt8(ascii: "&") {
                out.append(contentsOf: String(try reference()).utf8)
            } else {
                out.append(byte)
                at += 1
            }
        }
        guard next == quote else { throw fault() }
        at += 1
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func name() throws(ForeignListFault) -> String {
        let start = at
        while let byte = next, Self.isLetter(byte) || at > start && (0x30...0x39 ~= byte || byte == 0x2D || byte == 0x2E) {
            at += 1
            guard at - start <= Self.nameLimit else { throw fault(.tooLong(limit: Self.nameLimit)) }
        }
        guard at > start else { throw fault() }
        return String(decoding: bytes[start..<at], as: UTF8.self)
    }

    /// "&lt;", "&#60;", "&#x3C;".
    private mutating func reference() throws(ForeignListFault) -> Unicode.Scalar {
        let start = at + 1
        var end = start
        while end < bytes.count, end - start <= Self.nameLimit, Self.isLetter(bytes[end]) || 0x30...0x39 ~= bytes[end] || bytes[end] == 0x23 {
            end += 1
        }
        guard end > start, end < bytes.count, bytes[end] == UInt8(ascii: ";") else { throw fault() }
        let word = String(decoding: bytes[start..<end], as: UTF8.self)
        let sign: Unicode.Scalar
        switch word {
        case "amp": sign = "&"
        case "lt": sign = "<"
        case "gt": sign = ">"
        case "quot": sign = "\""
        case "apos": sign = "'"
        default:
            // A name that the file would have to declare first.
            guard word.hasPrefix("#") else { throw fault(.declares) }
            let isHex = word.hasPrefix("#x")
            guard let code = UInt32(word.dropFirst(isHex ? 2 : 1), radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code),
                  code > 0xFF || Self.isAllowed(UInt8(code)) else { throw fault() }
            sign = scalar
        }
        at = end + 1
        return sign
    }

    // MARK: Bytes

    private var next: UInt8? { at < bytes.count ? bytes[at] : nil }

    private func isHere(_ word: StaticString) -> Bool {
        guard bytes.count - at >= word.utf8CodeUnitCount else { return false }
        for place in 0..<word.utf8CodeUnitCount where bytes[at + place] != word.utf8Start[place] { return false }
        return true
    }

    private mutating func skipBlanks() {
        while at < bytes.count, Self.isBlank(bytes[at]) { at += 1 }
    }

    private mutating func skip(past word: StaticString) throws(ForeignListFault) {
        while at < bytes.count {
            if isHere(word) {
                at += word.utf8CodeUnitCount
                return
            }
            at += 1
        }
        throw fault()
    }

    private mutating func keep(_ more: ArraySlice<UInt8>) throws(ForeignListFault) {
        guard keepsText else { return }
        guard more.count <= limits.text - text.count else { throw fault(.tooLong(limit: limits.text)) }
        text.append(contentsOf: more)
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }
    private static func isAllowed(_ byte: UInt8) -> Bool { byte >= 0x20 || isBlank(byte) }
    private static func isLetter(_ byte: UInt8) -> Bool {
        0x61...0x7A ~= byte || 0x41...0x5A ~= byte || byte == 0x5F || byte == 0x3A || byte >= 0x80
    }
}
