import Foundation
import InstructionCore
import ProcessMemoryCore

/// What an instruction says of the value in memory it touches.
enum CodeValueType: Equatable {
    case whole(size: Int, isSigned: Bool)
    case float, double
    /// So many bytes, of which only the bytes are known.
    case bytes(Int)

    /// Nil when it touches none, or does not say.
    static func of(_ one: Instruction, as processor: InstructionProcessor) -> CodeValueType? {
        processor == .x86_64 ? intel(one) : arm(one)
    }

    private static func arm(_ one: Instruction) -> CodeValueType? {
        let name = one.mnemonic
        guard ["ld", "st", "cas", "swp"].contains(where: name.hasPrefix), !["ld1", "ld2", "ld3", "ld4", "st1", "st2", "st3", "st4"].contains(where: name.hasPrefix)
        else { return nil }
        // The register before the place: of `stxr w8, x0, [x1]` the second.
        let front = one.memory == nil ? one.words.dropLast() : one.words.prefix { !$0.hasPrefix("[") }
        guard let register = front.last, let letter = register.first else { return nil }
        if ["ldraa", "ldrab"].contains(name) { return .whole(size: 8, isSigned: false) }     // its b names a key
        switch letter {
        case "s" where register != "sp": return .float
        case "d": return .double
        case "q": return .bytes(16)
        case "h": return .whole(size: 2, isSigned: false)
        case "b": return .whole(size: 1, isSigned: false)
        case "x", "w": break
        default: return nil
        }
        if name.hasSuffix("sb") { return .whole(size: 1, isSigned: true) }
        if name.hasSuffix("sh") { return .whole(size: 2, isSigned: true) }
        if name.hasSuffix("sw") { return .whole(size: 4, isSigned: true) }
        if name.hasSuffix("b") { return .whole(size: 1, isSigned: false) }
        if name.hasSuffix("h") { return .whole(size: 2, isSigned: false) }
        return .whole(size: letter == "x" ? 8 : 4, isSigned: false)
    }

    private static func intel(_ one: Instruction) -> CodeValueType? {
        let name = one.mnemonic
        guard name != "lea", name != "nop", let end = one.operands.range(of: " ptr ") else { return nil }
        let word = one.operands[..<end.lowerBound].split(separator: " ").last.map(String.init) ?? ""
        let size = switch word {
        case "byte": 1
        case "word": 2
        case "dword": 4
        case "qword": 8
        case "xmmword": 16
        default: 0
        }
        guard size > 0 else { return nil }
        if size == 16 { return .bytes(16) }
        let isWhole = name.hasPrefix("cvtsi2") || name.hasPrefix("vcvtsi2") || name.hasPrefix("fi")
        let isDecimal = name.hasPrefix("f") && !["fild", "fnst", "fldcw", "fstcw"].contains(where: name.hasPrefix)
            || (name.hasSuffix("ss") || name.hasSuffix("sd") || name.contains("cvtss2") || name.contains("cvtsd2") || name.contains("cvttss2")
                || name.contains("cvttsd2")) && one.operands.contains("xmm")
        if isDecimal, !isWhole {
            if size == 4 { return .float }
            if size == 8 { return .double }
        }
        return .whole(size: size, isSigned: isWhole || name.hasPrefix("movsx"))
    }

    var size: Int {
        switch self {
        case .whole(let size, _), .bytes(let size): size
        case .float: 4
        case .double: 8
        }
    }

    /// "42", "4294967295 (0xffffffff, -1)", "1.5", "7f 23 03 d5". The same in each language: it is read beside code.
    func text(_ bytes: [UInt8]) -> String {
        let bits = CodeEye.number(bytes)
        switch self {
        case .float: return "\(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))"
        case .double: return "\(Double(bitPattern: bits))"
        case .bytes: return bytes.map(CodeText.pair).joined(separator: " ")
        case .whole(let size, let isSigned):
            let signed = Self.signed(bits, size)
            if isSigned { return "\(signed)" }
            if signed < 0 { return "\(bits) (\(CodeText.hex(bits)), \(signed))" }
            return bits < 10 ? "\(bits)" : "\(bits) (\(CodeText.hex(bits)))"
        }
    }

    static func signed(_ bits: UInt64, _ size: Int) -> Int64 {
        switch size {
        case 1: Int64(Int8(truncatingIfNeeded: bits))
        case 2: Int64(Int16(truncatingIfNeeded: bits))
        case 4: Int64(Int32(truncatingIfNeeded: bits))
        default: Int64(bitPattern: bits)
        }
    }

    // MARK: Texts and constants

    /// The text that begins here, in quotes: at least four characters, and all of it is text.
    static func quoted(_ bytes: [UInt8]) -> String? {
        let own = bytes.prefix { $0 != 0 }, isWhole = own.count < bytes.count
        var letters = Array(own)
        // A character that the end cuts.
        if !isWhole {
            for _ in 0..<3 where String(validating: letters, as: UTF8.self) == nil && !letters.isEmpty { letters.removeLast() }
        }
        guard let text = String(validating: letters, as: UTF8.self), text.unicodeScalars.count >= 4,
              text.unicodeScalars.allSatisfy({ $0 == "\n" || $0 == "\t" || $0 == "\r" || $0.properties.generalCategory != .control
                  && $0.properties.generalCategory != .unassigned && $0.properties.generalCategory != .privateUse }) else { return nil }
        return "\"" + ImageReadable.shown(text) + (isWhole ? "" : "…") + "\""
    }

    /// The other forms of a constant that is written as `word`: decimal, hex, with its sign, as text in the order of memory.
    /// Nil for a small one, which looks the same in all.
    static func forms(_ word: String, shift: UInt64, size: Int) -> [String]? {
        guard let written = CodeParts.number(word), shift < 64 else { return nil }
        let bits = (written << shift) & (size == 8 ? .max : 1 << UInt64(size * 8) - 1), sign = signed(bits, size)
        guard bits > 9 else { return nil }
        var out: [String] = []
        for form in [CodeText.hex(bits), "\(bits)", "\(sign)"] where form != word && !out.contains(form) { out.append(form) }
        var letters: [UInt8] = [], rest = bits
        while rest > 0 {
            letters.append(UInt8(truncatingIfNeeded: rest))
            rest >>= 8
        }
        if letters.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) {
            out.append("'" + String(decoding: letters, as: UTF8.self) + "'")
        }
        return out.isEmpty ? nil : out
    }
}
