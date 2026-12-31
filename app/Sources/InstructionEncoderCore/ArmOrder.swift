import Foundation
import InstructionCore

/// What a line means, whichever of its spellings was used: `cmp x0, #1` and `subs xzr, x0, #1` are one order. A typed line
/// and the line InstructionReader makes of its bytes must come to the same one.
struct ArmOrder: Equatable {
    var form: ArmForm
    var registers: [ArmRegister] = []
    /// The constant: with its shift counted in, a tested bit, a condition's number, or the bits of a number with a point.
    var value: UInt64 = 0
    var shift: ArmShift?
    var access: ArmAccess?
    var memory: InstructionMemory?
    /// ldur and its like, also where ldr was typed with a distance only they have room for.
    var isUnscaled = false
    /// The index is an x register read with a sign (sxtx).
    var isWideIndexSigned = false
    var target: UInt64?
}

/// An order, and what is needed to check it.
struct ArmOrderMade {
    var order: ArmOrder
    /// The names InstructionReader may print for it.
    var names: Set<String>
    /// movz and movn say themselves which bits they want.
    var constant: UInt32?
}

/// From a line to its order. All limits are checked here, where the places in the text are known.
struct ArmOrderMaker {
    private typealias Fault = InstructionFault
    let line: ArmLine
    let address: UInt64

    static func targetIndex(_ name: String) -> Int? {
        switch name {
        case "b", "bl": 0
        case "cbz", "cbnz", "adr", "adrp": 1
        case "tbz", "tbnz": 2
        default: condition(name) == nil ? nil : 0
        }
    }

    /// `b.eq` and `beq`.
    private static func condition(_ name: String) -> UInt64? {
        guard name.hasPrefix("b") else { return nil }
        return ArmCondition.number(String(name.dropFirst(name.hasPrefix("b.") ? 2 : 1)))
    }

    private static let offered: Set<String> = [
        "nop", "ret", "b", "bl", "br", "blr", "cbz", "cbnz", "tbz", "tbnz", "adr", "adrp", "mov", "movz", "movn", "movk",
        "add", "adds", "sub", "subs", "cmp", "cmn", "neg", "negs", "and", "ands", "orr", "eor", "tst", "mul",
        "ldr", "str", "ldrb", "strb", "ldrh", "strh", "ldrsw", "ldur", "stur", "ldurb", "sturb", "ldurh", "sturh", "ldursw",
        "ldp", "stp", "fmov", "fadd", "fsub", "fmul", "fdiv",
    ]

    /// Those a person may well type. Any other name is "not understood", which is as true.
    private static let known: Set<String> = [
        "adc", "adcs", "asr", "autiasp", "autibsp", "bfi", "bfxil", "bic", "bics", "blraa", "blrab", "braa", "brab", "brk", "bti",
        "cas", "ccmp", "ccmn", "cinc", "cinv", "clz", "cneg", "csel", "cset", "csetm", "csinc", "csinv", "csneg", "dmb", "dsb",
        "eon", "eret", "extr", "fabs", "fccmp", "fcmp", "fcmpe", "fcsel", "fcvt", "fcvtzs", "fcvtzu", "fmadd", "fmax", "fmin",
        "fmsub", "fneg", "fnmul", "fsqrt", "hint", "hlt", "hvc", "isb", "ld1", "ldadd", "ldar", "ldaxr", "ldnp", "ldpsw",
        "ldrsb", "ldrsh", "ldursb", "ldursh", "ldxr", "lsl", "lsr", "madd", "mneg", "movi", "mrs", "msr", "msub", "mvn", "ngc",
        "orn", "paciasp", "pacibsp", "prfm", "rbit", "retaa", "retab", "rev", "rev16", "rev32", "ror", "sbc", "sbfiz", "sbfx",
        "scvtf", "sdiv", "smaddl", "smulh", "smull", "st1", "stlr", "stlxr", "stnp", "stxr", "svc", "swp", "sxtb", "sxth",
        "sxtw", "ubfiz", "ubfx", "ucvtf", "udf", "udiv", "umaddl", "umulh", "umull", "uxtb", "uxth", "yield", "wfe", "wfi",
    ]

    static func make(_ text: String, target: UInt64?, at address: UInt64) throws(InstructionFault) -> ArmOrderMade {
        let line = try ArmLine(text, target: target) { name, place throws(InstructionFault) in
            guard offered.contains(name) || condition(name) != nil else {
                throw .init(known.contains(name) ? .notOffered : .notUnderstood, place)
            }
            return targetIndex(name)
        }
        return try ArmOrderMaker(line: line, address: address).make()
    }

    private func make() throws(InstructionFault) -> ArmOrderMade {
        let name = line.name
        func made(_ order: ArmOrder, _ names: Set<String>? = nil) -> ArmOrderMade { .init(order: order, names: names ?? [name]) }
        switch name {
        case "nop":
            try count(0)
            return made(.init(form: .nop))
        case "ret":
            try count(0 ... 1)
            return made(.init(form: .ret, registers: [line.operands.isEmpty ? .init(bank: .x, number: 30) : try register(0, [.x])]))
        case "br", "blr":
            try count(1)
            return made(.init(form: name == "br" ? .br : .blr, registers: [try register(0, [.x])]))
        case "b", "bl":
            try count(1)
            return made(.init(form: name == "b" ? .b : .bl, target: try jump(0, bits: 26)))
        case "cbz", "cbnz":
            try count(2)
            return made(.init(form: name == "cbz" ? .cbz : .cbnz, registers: [try register(0, [.x, .w])], target: try jump(1, bits: 19)))
        case "tbz", "tbnz":
            try count(3)
            var tested = try register(0, [.x, .w])
            let bit = try number(1, .whole(lowest: 0, highest: tested.bank == .x ? 63 : 31, step: 1))
            tested.bank = bit < 32 ? .w : .x   // one and the same instruction
            return made(.init(form: name == "tbz" ? .tbz : .tbnz, registers: [tested], value: bit, target: try jump(2, bits: 14)))
        case "adr", "adrp": return made(try nearAddress())
        case "mov": return try move()
        case "movz", "movn", "movk": return try moveQuarter()
        case "add", "adds", "sub", "subs", "cmp", "cmn", "neg", "negs": return try sum()
        case "and", "ands", "orr", "eor", "tst": return try logical()
        case "mul":
            try count(3)
            return made(.init(form: .mul, registers: try registers(3, [.x, .w])))
        case "ldp", "stp": return made(try pair())
        case "fmov": return try realMove()
        case "fadd", "fsub", "fmul", "fdiv":
            try count(3)
            let form: ArmForm = name == "fadd" ? .fadd : name == "fsub" ? .fsub : name == "fmul" ? .fmul : .fdiv
            return made(.init(form: form, registers: try registers(3, [.s, .d])))
        default:
            guard let condition = Self.condition(name) else { return try access() }
            try count(1)
            return made(.init(form: .bIf, value: condition, target: try jump(0, bits: 19)), ["b." + ArmCondition.names[Int(condition & 15)]])
        }
    }

    // MARK: Operands

    private func count(_ exactly: Int) throws(InstructionFault) { try count(exactly ... exactly) }

    private func count(_ wanted: ClosedRange<Int>) throws(InstructionFault) {
        if line.operands.count < wanted.lowerBound { throw .init(.notUnderstood, line.end) }
        if line.operands.count > wanted.upperBound { throw .init(.notUnderstood, line.operands[wanted.upperBound].place) }
    }

    private func operand(_ at: Int) throws(InstructionFault) -> ArmOperand {
        guard line.operands.indices.contains(at) else { throw .init(.notUnderstood, line.end) }
        return line.operands[at]
    }

    private func register(_ operand: ArmOperand, _ banks: Set<ArmRegister.Bank>, stack: Bool = false, zero: Bool = true)
        throws(InstructionFault) -> ArmRegister {
        guard case let .register(register) = operand.kind else { throw .init(.notUnderstood, operand.place) }
        guard banks.contains(register.bank), stack || !register.isStack, zero || !register.isZero else {
            throw .init(.registerNotPossible, operand.place)
        }
        return register
    }

    private func register(_ at: Int, _ banks: Set<ArmRegister.Bank>, stack: Bool = false, zero: Bool = true)
        throws(InstructionFault) -> ArmRegister {
        try register(operand(at), banks, stack: stack, zero: zero)
    }

    /// The first so many, all of one width.
    private func registers(_ count: Int, _ banks: Set<ArmRegister.Bank>) throws(InstructionFault) -> [ArmRegister] {
        var out = [try register(0, banks)]
        while out.count < count { out.append(try register(out.count, [out[0].bank])) }
        return out
    }

    private func number(_ at: Int) throws(InstructionFault) -> ArmNumber {
        let operand = try operand(at)
        guard case let .number(number) = operand.kind else { throw .init(.notUnderstood, operand.place) }
        return number
    }

    private func number(_ at: Int, _ room: InstructionRange) throws(InstructionFault) -> UInt64 {
        let number = try number(at)
        guard case let .whole(_, highest, step) = room, !number.isNegative, number.size <= highest, number.size % step == 0 else {
            throw .init(.constantDoesNotFit(room), try operand(at).place)
        }
        return number.size
    }

    /// `lsl #16` of a move and `lsl #12` of a sum.
    private func left(_ at: Int, _ room: InstructionRange) throws(InstructionFault) -> UInt64 {
        let operand = try operand(at)
        guard case let .shift(shift) = operand.kind, shift.kind == .lsl else { throw .init(.notUnderstood, operand.place) }
        guard case let .whole(_, highest, step) = room, shift.amount <= highest, shift.amount % step == 0 else {
            throw .init(.constantDoesNotFit(room), operand.place)
        }
        return shift.amount
    }

    // MARK: Addresses

    private func target(_ at: Int) throws(InstructionFault) -> (UInt64, Range<Int>) {
        let operand = try operand(at)
        switch operand.kind {
        case let .target(target): return (target, operand.place)
        case let .number(number):
            guard !number.isNegative else { throw .init(.notUnderstood, operand.place) }
            return (number.size, operand.place)
        default: throw .init(.notUnderstood, operand.place)
        }
    }

    private func reach(_ target: UInt64, from start: UInt64, _ lowest: Int64, _ highest: Int64, _ place: Range<Int>) throws(InstructionFault) {
        let distance = Int64(bitPattern: target &- start)
        guard (lowest ... highest).contains(distance) else {
            throw .init(.tooFar(distance: distance, lowest: lowest, highest: highest), place)
        }
    }

    private func jump(_ at: Int, bits: Int64) throws(InstructionFault) -> UInt64 {
        let (target, place) = try target(at)
        guard target % 4 == 0 else { throw .init(.notAligned(to: 4), place) }
        let half: Int64 = 1 << (bits + 1)   // in bytes
        try reach(target, from: address, -half, half - 4, place)
        return target
    }

    private func nearAddress() throws(InstructionFault) -> ArmOrder {
        try count(2)
        let register = try register(0, [.x])
        let (target, place) = try target(1)
        guard line.name == "adrp" else {
            try reach(target, from: address, -0x10_0000, 0xf_ffff, place)
            return .init(form: .adr, registers: [register], target: target)
        }
        guard target % 4096 == 0 else { throw .init(.notAligned(to: 4096), place) }
        try reach(target, from: address & ~4095, -0x1_0000_0000, 0xffff_f000, place)
        return .init(form: .adrp, registers: [register], target: target)
    }

    // MARK: Moves

    private func move() throws(InstructionFault) -> ArmOrderMade {
        try count(2)
        let first = try operand(0), second = try operand(1)
        if case let .register(from) = second.kind {
            for one in [first, second] {
                if case let .register(register) = one.kind, !register.isGeneral { throw .init(.notOffered, one.place) }   // fmov
            }
            let to = try register(first, [.x, .w], stack: true)
            guard to.isStack || from.isStack else {
                return .init(order: .init(form: .orr, registers: [to, .zero(to.bank), try register(second, [to.bank])]), names: ["mov"])
            }
            // By way of a sum with 0, which knows no zero register.
            _ = try register(first, [.x, .w], stack: true, zero: false)
            return .init(order: .init(form: .addConstant, registers: [to, try register(second, [to.bank], stack: true, zero: false)]),
                         names: ["mov"])
        }
        let to = try register(first, [.x, .w], stack: true)
        if to.isStack { throw .init(.notOffered, first.place) }
        let number = try number(1), isWide = to.bank == .x
        guard let bits = number.bits, isWide || (number.isNegative ? number.size <= 1 << 31 : bits <= 0xffff_ffff) else {
            throw .init(.constantDoesNotFit(.whole(lowest: isWide ? .min : -(1 << 31), highest: isWide ? .max : 0xffff_ffff, step: 1)), second.place)
        }
        let value = isWide ? bits : bits & 0xffff_ffff
        guard ArmConstant.word(value, isWide: isWide) != nil else { throw .init(.needsSeveral, second.place) }
        return .init(order: .init(form: .set, registers: [to], value: value), names: ["mov"])
    }

    private func moveQuarter() throws(InstructionFault) -> ArmOrderMade {
        try count(2 ... 3)
        let to = try register(0, [.x, .w]), isWide = to.bank == .x
        let part = try number(1, .whole(lowest: 0, highest: 0xffff, step: 1))
        let far = line.operands.count == 3 ? try left(2, .whole(lowest: 0, highest: isWide ? 48 : 16, step: 16)) : 0
        if line.name == "movk" {
            return .init(order: .init(form: .movk, registers: [to], value: part, shift: far == 0 ? nil : .init(kind: .lsl, amount: far)),
                         names: ["movk"])
        }
        let isInverted = line.name == "movn"
        return .init(order: .init(form: .set, registers: [to], value: ArmConstant.value(isInverted: isInverted, part, far / 16, isWide: isWide)),
                     names: [line.name, "mov"],
                     constant: ArmConstant.word(isInverted: isInverted, UInt32(truncatingIfNeeded: part), far / 16))
    }

    private func realMove() throws(InstructionFault) -> ArmOrderMade {
        try count(2)
        let to = try register(0, [.x, .w, .s, .d]), second = try operand(1)
        let value: Double
        switch second.kind {
        case .register:
            let from = try register(second, [.x, .w, .s, .d])
            let form: ArmForm
            switch (to.bank, from.bank) {
            case (.s, .s), (.d, .d): form = .fmov
            case (.w, .s), (.x, .d): form = .fmovToGeneral
            case (.s, .w), (.d, .x): form = .fmovFromGeneral
            default: throw .init(.registerNotPossible, second.place)
            }
            return .init(order: .init(form: form, registers: [to, from]), names: ["fmov"])
        case let .real(real): value = real
        case let .number(number): value = number.isNegative ? -Double(number.size) : Double(number.size)
        default: throw .init(.notUnderstood, second.place)
        }
        guard !to.isGeneral else { throw .init(.registerNotPossible, try operand(0).place) }
        guard ArmReal.code(value) != nil else { throw .init(.constantDoesNotFit(ArmReal.nearest(value)), second.place) }
        return .init(order: .init(form: .fmovConstant, registers: [to], value: value.bitPattern), names: ["fmov"])
    }

    // MARK: Sums

    private func sum() throws(InstructionFault) -> ArmOrderMade {
        let name = line.name
        let isPlus = ["add", "adds", "cmn"].contains(name), setsFlags = name != "add" && name != "sub" && name != "neg"
        // cmp and cmn have no place for the result, neg nothing to take away from.
        let isCompare = name == "cmp" || name == "cmn", isNegation = name == "neg" || name == "negs"
        let last = isCompare || isNegation ? 1 : 2
        try count(last + 1 ... last + 2)
        let operand = try operand(last)
        if case .number = operand.kind, !isNegation { return try sumWithConstant(last, isPlus: isPlus, setsFlags: setsFlags, isCompare: isCompare) }
        var shift: ArmShift?
        if line.operands.count == last + 2 { shift = try bend(last + 1, isLogical: false) }
        // With the stack pointer it is another form.
        for one in line.operands.prefix(last + 1) {
            if case let .register(register) = one.kind, register.isStack { throw .init(.notOffered, one.place) }
        }
        var all = try registers(last + 1, [.x, .w])
        if isCompare { all.insert(.zero(all[0].bank), at: 0) }
        if isNegation { all.insert(.zero(all[0].bank), at: 1) }
        try fits(shift, all[0], last + 1)
        let form: ArmForm = isPlus ? (setsFlags ? .adds : .add) : (setsFlags ? .subs : .sub)
        let names: Set<String> = switch name {
        case "adds", "cmn": [name, "cmn"]
        case "sub": ["sub", "neg"]
        case "subs", "cmp", "negs": [name, "cmp", "negs"]
        default: [name]
        }
        return .init(order: .init(form: form, registers: all, shift: shift), names: names)
    }

    private func sumWithConstant(_ last: Int, isPlus: Bool, setsFlags: Bool, isCompare: Bool) throws(InstructionFault) -> ArmOrderMade {
        var all: [ArmRegister] = []
        if isCompare {
            let from = try register(0, [.x, .w], stack: true, zero: false)
            all = [.zero(from.bank), from]
        } else {
            let to = try register(0, [.x, .w], stack: !setsFlags, zero: setsFlags)
            all = [to, try register(1, [to.bank], stack: true, zero: false)]
        }
        let number = try number(last), place = try operand(last).place
        func room(_ highest: UInt64, _ step: UInt64) -> InstructionRange {
            number.isNegative ? .whole(lowest: -Int64(highest), highest: 0, step: step) : .whole(lowest: 0, highest: highest, step: step)
        }
        var value = number.size
        if line.operands.count == last + 2 {
            let far = try left(last + 1, .whole(lowest: 0, highest: 12, step: 12))
            guard value <= 4095 else { throw .init(.constantDoesNotFit(room(4095, 1)), place) }
            value <<= far
        } else if value > 4095, value % 4096 != 0 || value > 0xfff000 {
            throw .init(.constantDoesNotFit(room(0xfff000, 4096)), place)
        }
        // Less a negative one is more.
        let adds = isPlus != number.isNegative
        let form: ArmForm = adds ? (setsFlags ? .addsConstant : .addConstant) : (setsFlags ? .subsConstant : .subConstant)
        let names: Set<String> = switch form {
        case .addConstant: value == 0 && all.contains { $0.isStack } ? ["mov"] : ["add"]
        case .subConstant: ["sub"]
        case .addsConstant: all[0].isZero ? ["cmn"] : ["adds"]
        default: all[0].isZero ? ["cmp"] : ["subs"]
        }
        return .init(order: .init(form: form, registers: all, value: value), names: names)
    }

    private func logical() throws(InstructionFault) -> ArmOrderMade {
        let name = line.name, last = name == "tst" ? 1 : 2
        try count(last + 1 ... last + 2)
        let operand = try operand(last)
        if case .number = operand.kind { throw .init(.notOffered, operand.place) }
        var shift: ArmShift?
        if line.operands.count == last + 2 { shift = try bend(last + 1, isLogical: true) }
        var all = try registers(last + 1, [.x, .w])
        if name == "tst" { all.insert(.zero(all[0].bank), at: 0) }
        try fits(shift, all[0], last + 1)
        let form: ArmForm = name == "and" ? .and : name == "orr" ? .orr : name == "eor" ? .eor : .ands
        let names: Set<String> = switch form {
        case .ands: all[0].isZero ? ["tst"] : ["ands"]
        case .orr: all[1].isZero && shift == nil ? ["mov"] : ["orr"]
        default: [name]
        }
        return .init(order: .init(form: form, registers: all, shift: shift), names: names)
    }

    /// The shift of the last register. nil when it moves nothing.
    private func bend(_ at: Int, isLogical: Bool) throws(InstructionFault) -> ArmShift? {
        let operand = try operand(at)
        guard case let .shift(shift) = operand.kind else { throw .init(.notUnderstood, operand.place) }
        switch shift.kind {
        case .lsl, .lsr, .asr: break
        case .ror: if !isLogical { throw .init(.notUnderstood, operand.place) }
        default: throw .init(isLogical ? .notUnderstood : .notOffered, operand.place)
        }
        return shift.amount == 0 ? nil : shift
    }

    private func fits(_ shift: ArmShift?, _ register: ArmRegister, _ at: Int) throws(InstructionFault) {
        let highest: UInt64 = register.bank == .x ? 63 : 31
        guard let shift, shift.amount > highest else { return }
        throw .init(.constantDoesNotFit(.whole(lowest: 0, highest: highest, step: 1)), try operand(at).place)
    }

    // MARK: Memory

    private func memory(_ at: Int) throws(InstructionFault) -> (ArmPlace, Range<Int>) {
        let operand = try operand(at)
        switch operand.kind {
        case let .memory(place): return (place, operand.place)
        case .number: throw .init(.notOffered, operand.place)   // a constant beside the code
        default: throw .init(.notUnderstood, operand.place)
        }
    }

    /// InstructionReader writes the distance behind `[x1]` without a sign: -8 is 0xfffffffffffffff8 there.
    private func distance(_ operand: ArmOperand, _ room: InstructionRange) throws(InstructionFault) -> Int64 {
        guard case let .number(number) = operand.kind else { throw .init(.notUnderstood, operand.place) }
        guard case let .whole(lowest, highest, step) = room, let bits = number.bits, highest <= UInt64(Int64.max) else {
            throw .init(.constantDoesNotFit(room), operand.place)
        }
        let distance = Int64(bitPattern: bits)
        guard distance >= lowest, distance <= Int64(highest) else {
            throw .init(.constantDoesNotFit(room), operand.place)
        }
        guard distance % Int64(step) == 0 else { throw .init(.notAligned(to: step), operand.place) }
        return distance
    }

    private func access() throws(InstructionFault) -> ArmOrderMade {
        let name = line.name, isUnscaledName = name.hasPrefix("ldur") || name.hasPrefix("stur")
        let scaledName = isUnscaledName ? "\(name.prefix(2))r\(name.dropFirst(4))" : name
        let unscaledName = isUnscaledName ? name : "\(name.prefix(2))ur\(name.dropFirst(3))"
        try count(2 ... 3)
        let first = try operand(0), moved = try register(first, [.x, .w, .s, .d])
        guard let access = ArmAccess.single(scaledName, moved.bank) else { throw .init(.registerNotPossible, first.place) }
        let (place, whole) = try memory(1)
        let base = try register(place.base, [.x], stack: true, zero: false)
        let size = Int64(1) << Int64(access.sizeBits)
        let near = InstructionRange.whole(lowest: -256, highest: 255, step: 1)
        var order = ArmOrder(form: .access, registers: [moved], access: access)
        if let index = place.index {
            guard !isUnscaledName else { throw .init(.notOffered, whole) }
            guard line.operands.count == 2 else { throw .init(.notUnderstood, try operand(2).place) }
            let register = try register(index, [.x, .w])
            var memory = InstructionMemory(base: base.name, index: register.name)
            var kind = ArmShift.Kind.lsl
            if let shift = place.shift, case let .shift(said) = shift.kind {
                kind = said.kind
                let isPossible: [ArmShift.Kind] = register.bank == .x ? [.lsl, .sxtx] : [.uxtw, .sxtw]
                guard [.lsl, .sxtx, .uxtw, .sxtw].contains(kind) else { throw .init(.notUnderstood, shift.place) }
                guard isPossible.contains(kind) else { throw .init(.registerNotPossible, index.place) }
                guard said.amount == 0 || said.amount == access.sizeBits else {
                    throw .init(.constantDoesNotFit(.whole(lowest: 0, highest: access.sizeBits, step: max(access.sizeBits, 1))), shift.place)
                }
                if said.amount != 0 { memory.scale = Int(size) }
            } else if register.bank == .w {
                throw .init(.registerNotPossible, index.place)   // with a sign or without?
            }
            memory.isIndexSigned = kind == .sxtw
            order.isWideIndexSigned = kind == .sxtx
            order.memory = memory
            return .init(order: order, names: [name])
        }
        if place.isWrittenBefore || line.operands.count == 3 {
            guard !isUnscaledName else { throw .init(.notOffered, whole) }
            // What would be left in the register is not said.
            if moved.isGeneral, moved.number == base.number, !base.isStack { throw .init(.registerNotPossible, first.place) }
            order.memory = try writtenBack(place, base, 2, near)
            return .init(order: order, names: [name])
        }
        var memory = InstructionMemory(base: base.name)
        let highest = 4095 * size
        if let distance = place.distance {
            // Where neither has room: the range that is nearer.
            let far = InstructionRange.whole(lowest: 0, highest: UInt64(highest), step: UInt64(size))
            guard case let .number(number) = distance.kind else { throw .init(.notUnderstood, distance.place) }
            let signed = number.bits.map { Int64(bitPattern: $0) }
            let isNear = signed.map { (-256 ... 255).contains($0) } ?? false
            order.isUnscaled = isUnscaledName || (isNear && ((signed ?? 0) < 0 || (signed ?? 0) % size != 0))
            let isBelow = number.isNegative || (signed ?? 0) < 0
            memory.distance = try self.distance(distance, order.isUnscaled || isBelow ? near : far)
        } else {
            order.isUnscaled = isUnscaledName
        }
        order.memory = memory
        return .init(order: order, names: [order.isUnscaled ? unscaledName : scaledName])
    }

    /// `[x1, #8]!` and `[x1], #8`, the second with its distance as the operand at `after`.
    private func writtenBack(_ place: ArmPlace, _ base: ArmRegister, _ after: Int, _ room: InstructionRange) throws(InstructionFault) -> InstructionMemory {
        let isAfter = line.operands.count > after
        guard let step = isAfter ? try operand(after) : place.distance else { throw .init(.notUnderstood, line.end) }
        // Both at once, or `[x1, #8], #8`.
        if isAfter, place.distance != nil { throw .init(.notUnderstood, step.place) }
        return .init(base: base.name, distance: try distance(step, room), writeBack: isAfter ? .after : .before)
    }

    private func pair() throws(InstructionFault) -> ArmOrder {
        try count(3 ... 4)
        let isLoad = line.name == "ldp"
        let two = try registers(2, [.x, .w, .s, .d]), secondPlace = try operand(1).place
        if isLoad, two[0] == two[1] { throw .init(.registerNotPossible, secondPlace) }
        let (place, whole) = try memory(2)
        let base = try register(place.base, [.x], stack: true, zero: false)
        guard place.index == nil else { throw .init(.notUnderstood, whole) }
        let access = ArmAccess.pair(isLoad: isLoad, two[0].bank)
        let size = Int64(1) << Int64(access.sizeBits)
        let room = InstructionRange.whole(lowest: -64 * size, highest: UInt64(63 * size), step: UInt64(size))
        var order = ArmOrder(form: .pair, registers: two, access: access, memory: .init(base: base.name))
        if place.isWrittenBefore || line.operands.count == 4 {
            for (at, one) in two.enumerated() where one.isGeneral && one.number == base.number && !base.isStack {
                throw .init(.registerNotPossible, try operand(at).place)
            }
            order.memory = try writtenBack(place, base, 3, room)
        } else if let distance = place.distance {
            order.memory?.distance = try self.distance(distance, room)
        }
        return order
    }
}
