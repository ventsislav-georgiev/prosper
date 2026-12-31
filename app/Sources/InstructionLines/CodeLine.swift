import Foundation
import InstructionCore
import ProcessMemoryCore

/// A piece of a line with one meaning. The view colours by it and never cuts a text itself.
public struct CodePart: Equatable, Sendable, PointerMapPrivate {
    public enum Meaning: String, CaseIterable, Sendable {
        /// The name of the instruction.
        case instruction
        case register, constant, address
        /// Of the program, made safe for drawing.
        case name
        /// A word of the language that is none of these: `ptr`, `lsl`, `eq`.
        case word
        /// Brackets, commas, blanks.
        case sign
    }

    public let text: String
    public let meaning: Meaning

    public init(_ text: String, _ meaning: Meaning) { (self.text, self.meaning) = (text, meaning) }
}

/// The one short text behind a line.
public struct CodeHint: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: String, Sendable { case target, value, constant }

    public let kind: Kind
    public let parts: [CodePart]
    /// The place it speaks of; none for a constant.
    public let address: UInt64?

    public var text: String { parts.map(\.text).joined() }
}

public struct CodeLine: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: Equatable, Sendable {
        case instruction(InstructionKind)
        /// A whole stretch that cannot be read, however long.
        case hole
    }

    public let address: UInt64
    /// The last one that belongs to the line.
    public let last: UInt64
    /// In the order of memory; none for a hole.
    public let bytes: [UInt8]
    public let kind: Kind
    /// Side by side they are the text of the instruction; "??" for a hole.
    public let parts: [CodePart]
    /// Where a jump or call goes, as far as it is known.
    public internal(set) var target: UInt64?
    public internal(set) var hint: CodeHint?
    /// Only for a conditional jump at which the program stands. Nil: not known.
    public internal(set) var willJump: Bool?
    /// Nil for a hole.
    public let instruction: Instruction?

    init(_ one: Instruction) {
        address = one.address
        bytes = one.bytes
        last = one.last
        kind = .instruction(one.kind)
        parts = CodeParts.parts(one)
        target = one.target
        instruction = one
    }

    init(hole: ClosedRange<UInt64>) {
        (address, last, bytes, kind) = (hole.lowerBound, hole.upperBound, [], .hole)
        parts = [CodePart("??", .sign)]
        instruction = nil
    }

    public var isReadable: Bool {
        switch kind {
        case .hole, .instruction(.unreadable): false
        case .instruction: true
        }
    }

    public var addressText: String { CodeText.hex(address) }
    public var bytesText: String { bytes.isEmpty ? "??" : bytes.map { CodeText.pair($0) }.joined(separator: " ") }
    public var text: String { parts.map(\.text).joined() }
    /// What VoiceOver reads: address, instruction, hint.
    public var spoken: String {
        let what = kind == .hole ? "cannot be read" : text
        return ([addressText, what] + (hint.map { [$0.text] } ?? [])).joined(separator: ", ")
    }
}

extension Instruction {
    /// The reader never gives one without bytes, and none over the end of all addresses is kept.
    var last: UInt64 { address &+ UInt64(max(length, 1) - 1) }
    var words: [String] { operands.components(separatedBy: ", ") }
}

enum CodeText {
    static func hex(_ number: UInt64) -> String { "0x" + String(number, radix: 16) }
    static func pair(_ byte: UInt8) -> String { (byte < 16 ? "0" : "") + String(byte, radix: 16) }

    /// Cut by scalars: one character can hold any number of them.
    static func cut(_ text: String, to limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: text.unicodeScalars.prefix(limit - 1))
        return String(out) + "…"
    }

    /// A stranger's name as it may be drawn.
    static func name(_ raw: String) -> String {
        cut(ImageReadable.shown(cut(ImageReadable.text(raw), to: CodeLimits.name)), to: CodeLimits.name)
    }

    /// "name + 0x1c"
    static func parts(_ name: CodeName) -> [CodePart] {
        let text = CodePart(self.name(name.name), .name)
        return name.offset == 0 ? [text] : [text, CodePart(" + ", .sign), CodePart(hex(name.offset), .constant)]
    }

    static func hint(_ kind: CodeHint.Kind, _ parts: [CodePart], at address: UInt64? = nil) -> CodeHint {
        var left = CodeLimits.hint, short: [CodePart] = []
        for part in parts where left > 0 {
            let text = cut(part.text, to: left)
            left -= text.unicodeScalars.count
            short.append(CodePart(text, part.meaning))
        }
        return CodeHint(kind: kind, parts: short, address: address)
    }
}

/// From the text of the operands to parts. The reader gives the text alone; it is made by us and never a stranger's.
enum CodeParts {
    static func parts(_ one: Instruction) -> [CodePart] {
        var out = [CodePart(one.mnemonic, one.kind == .unreadable ? .word : .instruction)]
        guard !one.operands.isEmpty else { return out }
        var signs = " ", known = Set(one.registersRead + one.registersWritten)
        for name in [one.memory?.base, one.memory?.index, one.memory?.segment] { if let name { known.insert(name) } }
        let places = [one.target, one.dataAddress].compactMap { $0 }
        func flush() {
            if !signs.isEmpty { out.append(CodePart(signs, .sign)) }
            signs = ""
        }
        let text = Array(one.operands.unicodeScalars)
        var at = 0
        while at < text.count {
            // A minus belongs to its number, unless it stands between two things: `[rbp - 8]`.
            let isMinus = text[at] == "-" && at + 1 < text.count && isDigit(text[at + 1])
            guard isMinus || isWord(text[at]) else {
                signs.unicodeScalars.append(text[at])
                at += 1
                continue
            }
            var end = at + 1
            while end < text.count, isWord(text[end]) { end += 1 }
            var word = String.UnicodeScalarView()
            word.append(contentsOf: text[at..<end])
            flush()
            let part = String(word)
            out.append(CodePart(part, meaning(part, known, places)))
            at = end
        }
        flush()
        return out
    }

    private static func meaning(_ word: String, _ known: Set<String>, _ places: [UInt64]) -> CodePart.Meaning {
        if let first = word.unicodeScalars.first, first == "-" || isDigit(first) {
            if let value = number(word), places.contains(value) { return .address }
            return .constant
        }
        return known.contains(word) || isRegister(word) ? .register : .word
    }

    private static func isDigit(_ sign: Unicode.Scalar) -> Bool { ("0"..."9").contains(sign) }
    private static func isWord(_ sign: Unicode.Scalar) -> Bool {
        isDigit(sign) || ("a"..."z").contains(sign) || ("A"..."Z").contains(sign) || sign == "_" || sign == "."
    }

    /// "0x1c", "-0x1c", "12": the bits. Nil for a number with a point and for one that is too long.
    static func number(_ word: String) -> UInt64? {
        let isMinus = word.hasPrefix("-"), digits = isMinus ? word.dropFirst() : word[...]
        let value = digits.hasPrefix("0x") ? UInt64(digits.dropFirst(2), radix: 16) : UInt64(digits)
        return value.map { isMinus ? 0 &- $0 : $0 }
    }

    /// Of both processors; the two have no word in common that means a register in one alone.
    static func isRegister(_ word: String) -> Bool {
        let plain = word.split(separator: ".").first.map(String.init) ?? word      // v0.8b
        if fixed.contains(plain) { return true }
        let letters = plain.prefix { !($0.isASCII && $0.isNumber) }, rest = plain.dropFirst(letters.count)
        guard ["x", "w", "v", "b", "h", "s", "d", "q", "z", "p", "r", "xmm", "ymm", "zmm", "mm", "k", "cr", "dr", "st"].contains(letters) else { return false }
        let digits = letters == "r" && rest.last.map({ "dwb".contains($0) }) == true ? rest.dropLast() : rest
        guard digits.count <= 2, let number = Int(digits) else { return false }
        return number < 32
    }

    private static let fixed: Set<String> = {
        var all: Set<String> = ["sp", "wsp", "xzr", "wzr", "nzcv", "rip", "eip", "rflags", "eflags", "cs", "ds", "es", "fs", "gs", "ss", "st",
                                "al", "ah", "bl", "bh", "cl", "ch", "dl", "dh", "sil", "dil", "bpl", "spl"]
        for one in ["ax", "bx", "cx", "dx", "si", "di", "bp", "sp"] { all.formUnion([one, "e" + one, "r" + one]) }
        return all
    }()
}
