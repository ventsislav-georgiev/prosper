import Foundation

/// #3393: JSON as it stands in a file, so that what this version does not know can be written back: a number stays the text it
/// was. A name said twice in one object is refused.
enum KeptJSON: Equatable, Sendable {
    case object([String: KeptJSON])
    case array([KeptJSON])
    case text(String)
    case number(String)
    case bool(Bool)
    case null

    var isContainer: Bool {
        switch self {
        case .object, .array: true
        default: false
        }
    }
}

/// Fields of a file that this version does not know.
public struct KeptExtra: Equatable, Sendable {
    var fields: [String: KeptJSON] = [:]

    init(_ fields: [String: KeptJSON] = [:]) { self.fields = fields }

    /// Of a field that both have, the own one stays.
    func adding(_ other: KeptExtra) -> KeptExtra { KeptExtra(fields.merging(other.fields) { own, _ in own }) }
}

struct KeptJSONFault: Error {
    let reason: KeptFileFault.Reason
    /// The byte where reading stopped.
    var at = 0
}

// MARK: Reading

struct KeptJSONReader {
    private let bytes: [UInt8]
    private let limits: KeptFileLimits
    private var at = 0
    private var values = 0

    static func read(_ bytes: [UInt8], limits: KeptFileLimits) throws(KeptJSONFault) -> KeptJSON {
        var reader = KeptJSONReader(bytes: bytes, limits: limits)
        let value = try reader.value(1)
        reader.skipBlanks()
        guard reader.at == bytes.count else { throw reader.fault() }
        return value
    }

    private init(bytes: [UInt8], limits: KeptFileLimits) { (self.bytes, self.limits) = (bytes, limits) }

    private var next: UInt8? { at < bytes.count ? bytes[at] : nil }

    private func fault(_ reason: KeptFileFault.Reason = .damaged) -> KeptJSONFault { KeptJSONFault(reason: reason, at: at) }

    private mutating func skipBlanks() {
        while let next, next == 0x20 || next == 0x0A || next == 0x0D || next == 0x09 { at += 1 }
    }

    /// Passes over this sign and the blanks around it.
    private mutating func take(_ sign: Unicode.Scalar) -> Bool {
        skipBlanks()
        guard next == UInt8(ascii: sign) else { return false }
        at += 1
        skipBlanks()
        return true
    }

    private mutating func value(_ depth: Int) throws(KeptJSONFault) -> KeptJSON {
        skipBlanks()
        values += 1
        guard values <= limits.values else { throw fault(.tooLong) }
        guard depth <= limits.nesting else { throw fault(.nested) }
        switch next {
        case UInt8(ascii: "{"): return try object(depth)
        case UInt8(ascii: "["): return try array(depth)
        case UInt8(ascii: "\""): return .text(try text())
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        default: return .number(try number())
        }
    }

    private mutating func object(_ depth: Int) throws(KeptJSONFault) -> KeptJSON {
        var fields: [String: KeptJSON] = [:]
        _ = take("{")
        if take("}") { return .object(fields) }
        repeat {
            guard next == UInt8(ascii: "\"") else { throw fault() }
            let start = at, name = try text()
            guard take(":") else { throw fault() }
            let value = try value(depth + 1)
            guard fields.updateValue(value, forKey: name) == nil else { throw KeptJSONFault(reason: .twice, at: start) }
        } while take(",")
        guard take("}") else { throw fault() }
        return .object(fields)
    }

    private mutating func array(_ depth: Int) throws(KeptJSONFault) -> KeptJSON {
        var items: [KeptJSON] = []
        _ = take("[")
        if take("]") { return .array(items) }
        repeat { items.append(try value(depth + 1)) } while take(",")
        guard take("]") else { throw fault() }
        return .array(items)
    }

    private mutating func word(_ word: String, _ value: KeptJSON) throws(KeptJSONFault) -> KeptJSON {
        guard bytes[at...].starts(with: word.utf8) else { throw fault() }
        at += word.utf8.count
        return value
    }

    /// Checked and kept as text; nothing is worked out.
    private mutating func number() throws(KeptJSONFault) -> String {
        let start = at
        func isDigit(_ byte: UInt8?) -> Bool { byte.map { (0x30...0x39).contains($0) } ?? false }
        func digits() throws(KeptJSONFault) {
            guard isDigit(next) else { throw fault() }
            while isDigit(next) { at += 1 }
        }
        if next == UInt8(ascii: "-") { at += 1 }
        if next == UInt8(ascii: "0") { at += 1 } else { try digits() }
        if next == UInt8(ascii: ".") {
            at += 1
            try digits()
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            at += 1
            if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { at += 1 }
            try digits()
        }
        return String(decoding: bytes[start..<at], as: UTF8.self)
    }

    private mutating func text() throws(KeptJSONFault) -> String {
        var out: [UInt8] = []
        at += 1
        while let byte = next {
            guard out.count <= limits.text else { throw fault(.tooLong) }
            at += 1
            switch byte {
            case UInt8(ascii: "\""):
                guard let text = String(validating: out, as: UTF8.self) else { throw fault() }
                return text
            case UInt8(ascii: "\\"): out.append(contentsOf: String(try escaped()).utf8)
            case 0..<0x20: throw fault()
            default: out.append(byte)
            }
        }
        throw fault()
    }

    private mutating func escaped() throws(KeptJSONFault) -> Unicode.Scalar {
        guard let kind = next else { throw fault() }
        at += 1
        switch kind {
        case UInt8(ascii: "\""): return "\""
        case UInt8(ascii: "\\"): return "\\"
        case UInt8(ascii: "/"): return "/"
        case UInt8(ascii: "b"): return "\u{8}"
        case UInt8(ascii: "f"): return "\u{C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"):
            let first = try unit()
            if let scalar = Unicode.Scalar(first) { return scalar }
            // The first half of a pair; the second has to follow.
            guard first < 0xDC00, bytes[at...].starts(with: "\\u".utf8) else { throw fault() }
            at += 2
            let second = try unit()
            guard (0xDC00...0xDFFF).contains(second),
                  let scalar = Unicode.Scalar(0x10000 + (first - 0xD800) << 10 + (second - 0xDC00)) else { throw fault() }
            return scalar
        default: throw fault()
        }
    }

    /// Four hexadecimal digits.
    private mutating func unit() throws(KeptJSONFault) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = next, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { throw fault() }
            value = value << 4 | UInt32(digit)
            at += 1
        }
        return value
    }
}

// MARK: Writing

/// Sorted names, two blanks a level, a list of plain values on one line. Refuses what the reader would.
struct KeptJSONWriter {
    private(set) var out: [UInt8] = []
    private let limits: KeptFileLimits
    private var values = 0

    static func write(_ value: KeptJSON, limits: KeptFileLimits) throws(KeptJSONFault) -> [UInt8] {
        var writer = KeptJSONWriter(limits: limits)
        try writer.add(value, 1)
        writer.out.append(0x0A)
        guard writer.out.count <= limits.bytes else { throw KeptJSONFault(reason: .tooLarge(limit: limits.bytes)) }
        return writer.out
    }

    private init(limits: KeptFileLimits) { self.limits = limits }

    private mutating func add(_ value: KeptJSON, _ depth: Int) throws(KeptJSONFault) {
        values += 1
        guard values <= limits.values else { throw KeptJSONFault(reason: .tooLong) }
        guard depth <= limits.nesting else { throw KeptJSONFault(reason: .nested) }
        guard out.count <= limits.bytes else { throw KeptJSONFault(reason: .tooLarge(limit: limits.bytes)) }
        switch value {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let value): out.append(contentsOf: (value ? "true" : "false").utf8)
        case .number(let text): out.append(contentsOf: text.utf8)
        case .text(let text): try add(text)
        case .array(let items) where !items.contains(where: \.isContainer):
            out.append(UInt8(ascii: "["))
            for (at, item) in items.enumerated() {
                if at > 0 { out.append(contentsOf: ", ".utf8) }
                try add(item, depth + 1)
            }
            out.append(UInt8(ascii: "]"))
        case .array(let items):
            for (at, item) in items.enumerated() {
                line(at == 0 ? "[" : ",", depth)
                try add(item, depth + 1)
            }
            line("", depth - 1)
            out.append(UInt8(ascii: "]"))
        case .object(let fields):
            for (at, name) in fields.keys.sorted().enumerated() {
                line(at == 0 ? "{" : ",", depth)
                try add(name)
                out.append(contentsOf: ": ".utf8)
                try add(fields[name] ?? .null, depth + 1)
            }
            if fields.isEmpty { out.append(UInt8(ascii: "{")) } else { line("", depth - 1) }
            out.append(UInt8(ascii: "}"))
        }
    }

    private mutating func line(_ before: String, _ depth: Int) {
        out.append(contentsOf: before.utf8)
        out.append(0x0A)
        out.append(contentsOf: repeatElement(0x20, count: depth * 2))
    }

    /// Signs without a picture are spelled out, as `KeptText` does.
    private mutating func add(_ text: String) throws(KeptJSONFault) {
        guard text.utf8.count <= limits.text else { throw KeptJSONFault(reason: .tooLong) }
        out.append(UInt8(ascii: "\""))
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: "\\\"".utf8)
            case "\\": out.append(contentsOf: "\\\\".utf8)
            case "\n": out.append(contentsOf: "\\n".utf8)
            case "\t": out.append(contentsOf: "\\t".utf8)
            case _ where KeptText.isHidden(scalar):
                for unit in UTF16.encode(scalar) ?? .init() {
                    let digits = String(unit, radix: 16, uppercase: true)
                    out.append(contentsOf: ("\\u" + String(repeating: "0", count: 4 - digits.count) + digits).utf8)
                }
            default: out.append(contentsOf: String(scalar).utf8)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}
