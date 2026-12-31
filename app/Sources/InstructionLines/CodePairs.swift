import Foundation
import InstructionCore

/// An address that ARM code makes in two steps: `adrp` gives the page, a later `add`, load or store the rest.
enum CodePairs {
    /// So many unrelated instructions may stand between the two.
    static let between = 2

    struct Found: Equatable {
        let address: UInt64
        /// The second one loads from there or stores there; else it only makes the address.
        let isAccess: Bool
    }

    /// The address the line `number` completes. `entries` are places that are jumped to: who comes from there did not pass
    /// what stands before.
    static func address(of number: Int, in lines: [CodeLine], entries: Set<UInt64>) -> Found? {
        guard lines.indices.contains(number), let second = lines[number].instruction, second.kind == .other,
              !entries.contains(second.address), let (base, distance, isAccess) = rest(second) else { return nil }
        for step in 1...(between + 1) {
            guard number - step >= 0, let one = lines[number - step].instruction, one.kind == .other,
                  lines[number - step].last &+ 1 == lines[number - step + 1].address else { return nil }
            if one.registersWritten.contains(where: { wide($0) == base }) {
                guard one.mnemonic == "adrp", let page = one.dataAddress else { return nil }
                return Found(address: page &+ distance, isAccess: isAccess)
            }
            if entries.contains(one.address) { return nil }
        }
        return nil
    }

    /// The register it builds on, and what it adds.
    private static func rest(_ one: Instruction) -> (String, UInt64, Bool)? {
        if one.mnemonic == "add" {
            let words = one.words
            guard words.count == 3 || words.count == 4, words[0].hasPrefix("x"), words[1].hasPrefix("x"), words[1] != "xzr",
                  words[2].hasPrefix("#"), let number = CodeParts.number(String(words[2].dropFirst())) else { return nil }
            if words.count == 3 { return (words[1], number, false) }
            return words[3] == "lsl #12" ? (words[1], number << 12, false) : nil
        }
        guard one.mnemonic.hasPrefix("ld") || one.mnemonic.hasPrefix("st"), let place = one.memory, let base = place.base,
              base.hasPrefix("x"), base != "xzr" else { return nil }
        // With the step behind it is the base alone.
        if place.writeBack == .after { return (base, 0, true) }
        return place.index == nil ? (base, UInt64(bitPattern: place.distance), true) : nil
    }

    /// Who writes w8 writes x8.
    private static func wide(_ register: String) -> String { register.hasPrefix("w") ? "x" + register.dropFirst() : register }
}

/// A table jump: a few instructions that only fetch an address and go there.
enum CodeStub {
    /// The place in memory that holds the address, for `bytes` that begin at `address`.
    static func slot(_ bytes: [UInt8], at address: UInt64, as processor: InstructionProcessor) -> UInt64? {
        guard let all = try? InstructionReader.read(bytes, at: address, as: processor), let first = all.first else { return nil }
        if processor == .x86_64 {
            // Some begin with a mark for the processor's own check of jumps.
            let jump = first.mnemonic == "endbr64" ? all.dropFirst().first : first
            return jump?.kind == .jump ? jump?.dataAddress : nil
        }
        // adrp, ldr, br; with signatures adrp, add, ldr, braa.
        guard first.mnemonic == "adrp", let page = first.dataAddress, var holder = first.registersWritten.first else { return nil }
        var place = page
        for one in all.dropFirst() {
            if one.mnemonic == "add", one.words.count == 3, one.words[1] == holder, one.words[2].hasPrefix("#"),
               let more = CodeParts.number(String(one.words[2].dropFirst())) {
                (place, holder) = (place &+ more, one.words[0])
            } else if one.mnemonic == "ldr", let memory = one.memory, memory.base == holder, memory.index == nil, memory.writeBack == .none {
                let next = all.first { $0.address == one.last &+ 1 }
                guard let next, next.kind == .jump, next.target == nil, next.words.first == one.words.first else { return nil }
                return place &+ UInt64(bitPattern: memory.distance)
            } else { return nil }
        }
        return nil
    }
}
