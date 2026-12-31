import Foundation
import InstructionCore
import ProcessMemoryCore

/// Puts what is known beside the lines of one page. It ends with the page, and with it every text of memory it has read.
struct CodeHints {
    let eye: CodeEye
    let stopped: CodeStop?
    /// Something a hint speaks of is still loading.
    private(set) var isWaiting = false

    init(eye: CodeEye, stopped: CodeStop?) { (self.eye, self.stopped) = (eye, stopped) }

    mutating func hinted(_ lines: [CodeLine], before: [CodeLine]) -> [CodeLine] {
        let all = before + lines, entries = Set(all.compactMap(\.target))
        var out = lines, last: (range: ClosedRange<UInt64>, processor: InstructionProcessor)?
        for at in out.indices {
            guard let one = out[at].instruction, one.kind != .unreadable else { continue }
            if last?.range.contains(one.address) != true {
                guard case .readable(let range, let processor) = eye.area(one.address) else { continue }
                last = (range, processor)
            }
            guard let processor = last?.processor else { continue }
            let isHere = stopped?.address == one.address
            if isHere, one.kind == .conditionalJump { out[at].willJump = stopped?.willJump(one) }
            if isHere, one.target == nil, one.kind == .jump || one.kind == .call, let register = one.words.first {
                out[at].target = stopped?.value(register).map { Self.plain($0, processor) }
            }
            let pair = processor == .x86_64 ? nil : CodePairs.address(of: before.count + at, in: all, entries: entries)
            out[at].hint = target(one, out[at].target, processor) ?? value(one, pair, processor) ?? constant(one, out[at].parts, processor)
        }
        return out
    }

    /// Without the signature in the upper bits, which arm64e puts there.
    private static func plain(_ pointer: UInt64, _ processor: InstructionProcessor) -> UInt64 {
        processor == .arm64e ? pointer & 0x7fff_ffff_ffff : pointer
    }

    // MARK: Target

    private mutating func target(_ one: Instruction, _ target: UInt64?, _ processor: InstructionProcessor) -> CodeHint? {
        guard one.kind == .jump || one.kind == .conditionalJump || one.kind == .call else { return nil }
        guard let target else {
            // A call through memory: `call [rip + x]`, or with the registers of now.
            guard let slot = one.dataAddress ?? stopped?.address(of: one), let goal = pointer(at: slot, processor) else { return nil }
            return CodeText.hint(.target, named(goal), at: goal)
        }
        if let goal = behind(target), let name = eye.names?.name(near: goal) { return CodeText.hint(.target, CodeText.parts(name), at: goal) }
        guard let name = eye.names?.name(near: target) else {
            // The address stands in the instruction already, unless a register gave it.
            return one.target == nil ? CodeText.hint(.target, [CodePart(CodeText.hex(target), .address)], at: target) : nil
        }
        return CodeText.hint(.target, CodeText.parts(name), at: target)
    }

    /// Where a table jump at the address leads, over one of them and no further.
    private mutating func behind(_ target: UInt64) -> UInt64? {
        guard case .readable(let area, let processor) = eye.area(target) else { return nil }
        let run = eye.run(from: target, most: 16, in: area)
        guard let slot = CodeStub.slot(run.bytes, at: target, as: processor) else {
            if run.end == .loading { isWaiting = true }
            return nil
        }
        return pointer(at: slot, processor)
    }

    private func named(_ address: UInt64) -> [CodePart] {
        eye.names?.name(near: address).map(CodeText.parts) ?? [CodePart(CodeText.hex(address), .address)]
    }

    private mutating func few(_ address: UInt64, _ count: Int) -> [UInt8]? {
        switch eye.few(address, count) {
        case .bytes(let bytes): return bytes
        case .hole: return nil
        case .loading:
            isWaiting = true
            return nil
        }
    }

    private mutating func pointer(at address: UInt64, _ processor: InstructionProcessor) -> UInt64? {
        few(address, 8).map { Self.plain(CodeEye.number($0), processor) }
    }

    // MARK: Value

    private mutating func value(_ one: Instruction, _ pair: CodePairs.Found?, _ processor: InstructionProcessor) -> CodeHint? {
        let type = CodeValueType.of(one, as: processor)
        /// Whether the text of the instruction shows the address already.
        let isWritten = one.memory == nil && pair == nil
        guard one.mnemonic != "adrp", one.mnemonic != "nop", let address = pair?.address ?? one.dataAddress ?? stopped?.address(of: one) else { return nil }
        var parts: [CodePart] = []
        if let name = eye.names?.name(near: address) { parts = CodeText.parts(name) } else if !isWritten {
            parts = [CodePart(CodeText.hex(address), .address)]
        }
        // The start of a function holds code and no value.
        let isCode = type == nil && CodeFunctions.function(at: address, names: eye.names) != nil
        if !isCode, let value = type.map({ known(address, $0, processor) }) ?? guessed(address, processor) {
            if !parts.isEmpty { parts.append(CodePart(": ", .sign)) }
            parts += value
        }
        return parts.isEmpty ? nil : CodeText.hint(.value, parts, at: address)
    }

    private mutating func known(_ address: UInt64, _ type: CodeValueType, _ processor: InstructionProcessor) -> [CodePart]? {
        guard let bytes = few(address, type.size) else { return nil }
        if type == .whole(size: 8, isSigned: false), let found = pointed(CodeEye.number(bytes), processor) { return found }
        return [CodePart(type.text(bytes), .constant)]
    }

    /// A pointer with what it leads to, a text, or a number, whichever fits first.
    private mutating func guessed(_ address: UInt64, _ processor: InstructionProcessor) -> [CodePart]? {
        guard case .readable(let area, _) = eye.area(address) else {
            if case .loading = eye.area(address) { isWaiting = true }
            return nil
        }
        let run = eye.run(from: address, most: CodeLimits.textBytes, in: area)
        if run.end == .loading { isWaiting = true }
        if address % 8 == 0, run.bytes.count >= 8, let found = pointed(CodeEye.number(run.bytes), processor) { return found }
        if let text = CodeValueType.quoted(run.bytes) { return [CodePart(text, .constant)] }
        guard run.bytes.count >= 4 else { return nil }
        return [CodePart(CodeValueType.whole(size: 4, isSigned: false).text(Array(run.bytes.prefix(4))), .constant)]
    }

    /// "0x100008000 → name", or the text there. Nil when the number is no pointer.
    private mutating func pointed(_ number: UInt64, _ processor: InstructionProcessor) -> [CodePart]? {
        let goal = Self.plain(number, processor)
        guard goal >= 4_096, case .readable(let area, _) = eye.area(goal) else { return nil }
        let start = [CodePart(CodeText.hex(goal), .address)], arrow = CodePart(" → ", .sign)
        if let name = eye.names?.name(near: goal) { return start + [arrow] + CodeText.parts(name) }
        let run = eye.run(from: goal, most: CodeLimits.textBytes, in: area)
        if run.end == .loading { isWaiting = true }
        return CodeValueType.quoted(run.bytes).map { start + [arrow, CodePart($0, .constant)] } ?? start
    }

    // MARK: Constant

    /// The first constant that is no distance of a memory place.
    private func constant(_ one: Instruction, _ parts: [CodePart], _ processor: InstructionProcessor) -> CodeHint? {
        guard one.kind == .other, one.mnemonic != "adrp" else { return nil }
        var depth = 0
        for (at, part) in parts.enumerated() {
            for sign in part.text.unicodeScalars where part.meaning == .sign { depth += sign == "[" ? 1 : sign == "]" ? -1 : 0 }
            guard part.meaning == .constant, depth == 0 else { continue }
            // `#1, lsl #12` is one number.
            var shift: UInt64 = 0
            if parts.count > at + 4, parts[at + 2].text == "lsl" { shift = CodeParts.number(parts[at + 4].text) ?? 0 }
            guard let forms = CodeValueType.forms(part.text, shift: shift, size: Self.size(one, parts, processor)) else { return nil }
            let shown = forms.flatMap { [CodePart(", ", .sign), CodePart($0, .constant)] }.dropFirst()
            return CodeText.hint(.constant, Array(shown))
        }
        return nil
    }

    /// Of the number an instruction works with, by its first register or its memory.
    private static func size(_ one: Instruction, _ parts: [CodePart], _ processor: InstructionProcessor) -> Int {
        if processor == .x86_64, let type = CodeValueType.of(one, as: processor) { return min(type.size, 8) }
        guard let register = parts.first(where: { $0.meaning == .register })?.text else { return 8 }
        if processor != .x86_64 { return register.hasPrefix("w") ? 4 : 8 }
        if register.hasSuffix("l") || register.hasSuffix("h") || register.hasPrefix("r") && register.hasSuffix("b") { return 1 }
        if register.hasPrefix("e") || register.hasPrefix("r") && register.hasSuffix("d") { return 4 }
        return register.hasPrefix("r") ? 8 : 2
    }
}
