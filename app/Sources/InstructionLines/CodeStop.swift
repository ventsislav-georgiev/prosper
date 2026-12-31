import Foundation
import InstructionCore
import ProcessMemoryCore

/// Where a stopped thread stands, and its registers.
public struct CodeStop: Sendable, PointerMapPrivate {
    public let address: UInt64
    /// By the name of the whole register: `x0`, `sp`, `nzcv`; `rax`, `rflags`. The flags lie as the processor has them.
    public let registers: [String: UInt64]

    public init(at address: UInt64, registers: [String: UInt64]) { (self.address, self.registers) = (address, registers) }

    /// What a register or a part of one holds. Nil when it is not known.
    func value(_ name: String) -> UInt64? {
        if let whole = registers[name] { return whole }
        switch name {
        case "xzr", "wzr": return 0
        case "wsp": return registers["sp"].map { $0 & 0xffff_ffff }
        case "eflags": return registers["rflags"]
        default: break
        }
        if name.hasPrefix("w") { return registers["x" + name.dropFirst()].map { $0 & 0xffff_ffff } }
        if name.hasPrefix("e") { return registers["r" + name.dropFirst()].map { $0 & 0xffff_ffff } }
        if name.hasPrefix("r"), name.hasSuffix("d") { return registers[String(name.dropLast())].map { $0 & 0xffff_ffff } }
        return nil
    }

    /// The address a memory operand means now.
    func address(of one: Instruction) -> UInt64? {
        guard let place = one.memory else { return nil }
        if let known = one.dataAddress { return known }
        // The start of these two is in no register that is given.
        guard place.segment != "fs", place.segment != "gs" else { return nil }
        guard place.base != nil || place.index != nil else { return nil }
        var sum: UInt64 = 0
        if let base = place.base {
            guard let value = value(base) else { return nil }
            sum = value
        }
        if place.writeBack == .after { return sum }
        if let index = place.index {
            guard var value = value(index) else { return nil }
            if place.isIndexSigned { value = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: value))) }
            sum = sum &+ value &* UInt64(max(place.scale, 0))
        }
        sum = sum &+ UInt64(bitPattern: place.distance)
        // With 32-bit registers Intel counts in 32 bits.
        return place.base?.hasPrefix("e") == true || place.index?.hasPrefix("e") == true ? sum & 0xffff_ffff : sum
    }

    /// Whether a conditional jump jumps. Nil when the flags or the register are not known, or the condition is no such one.
    public func willJump(_ one: Instruction) -> Bool? {
        guard one.kind == .conditionalJump || one.mnemonic.hasPrefix("b.") else { return nil }
        let words = one.words
        if one.mnemonic.hasPrefix("b.") || one.mnemonic.hasPrefix("bc.") {
            guard let flags = value("nzcv") else { return nil }
            return Self.arm(one.mnemonic.split(separator: ".").last.map(String.init) ?? "", flags)
        }
        switch one.mnemonic {
        case "cbz": return words.first.flatMap(value).map { $0 == 0 }
        case "cbnz": return words.first.flatMap(value).map { $0 != 0 }
        case "tbz", "tbnz":
            guard words.count == 3, words[1].hasPrefix("#"), let bit = CodeParts.number(String(words[1].dropFirst())), bit < 64,
                  let value = value(words[0]) else { return nil }
            return (value >> bit & 1 == 1) == (one.mnemonic == "tbnz")
        case "jrcxz": return value("rcx").map { $0 == 0 }
        case "jecxz": return value("ecx").map { $0 == 0 }
        case "loop", "loope", "loopne":
            // It counts down first. With the prefix for short addresses it would count in ecx, and says so nowhere.
            guard !one.bytes.contains(0x67), let count = value("rcx") else { return nil }
            if one.mnemonic == "loop" { return count != 1 }
            guard let flags = value("rflags") else { return nil }
            return count != 1 && (flags >> 6 & 1 == 1) == (one.mnemonic == "loope")
        default:
            guard one.mnemonic.hasPrefix("j"), let flags = value("rflags") else { return nil }
            return Self.intel(String(one.mnemonic.dropFirst()), flags)
        }
    }

    private static func arm(_ condition: String, _ flags: UInt64) -> Bool? {
        let n = flags >> 31 & 1 == 1, z = flags >> 30 & 1 == 1, c = flags >> 29 & 1 == 1, v = flags >> 28 & 1 == 1
        return switch condition {
        case "eq": z
        case "ne": !z
        case "hs", "cs": c
        case "lo", "cc": !c
        case "mi": n
        case "pl": !n
        case "vs": v
        case "vc": !v
        case "hi": c && !z
        case "ls": !c || z
        case "ge": n == v
        case "lt": n != v
        case "gt": !z && n == v
        case "le": z || n != v
        case "al", "nv": true            // both always
        default: nil
        }
    }

    private static func intel(_ condition: String, _ flags: UInt64) -> Bool? {
        let c = flags & 1 == 1, p = flags >> 2 & 1 == 1, z = flags >> 6 & 1 == 1, s = flags >> 7 & 1 == 1, o = flags >> 11 & 1 == 1
        return switch condition {
        case "o": o
        case "no": !o
        case "b": c
        case "ae": !c
        case "e": z
        case "ne": !z
        case "be": c || z
        case "a": !c && !z
        case "s": s
        case "ns": !s
        case "p": p
        case "np": !p
        case "l": s != o
        case "ge": s == o
        case "le": z || s != o
        case "g": !z && s == o
        default: nil
        }
    }
}
