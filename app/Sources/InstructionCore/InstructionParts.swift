internal import CCapstone
import Foundation

/// From the C reader's record of one instruction to ours. Everything is copied: the record is used again for the next one.
enum InstructionParts {
    typealias Record = UnsafeMutablePointer<cs_insn>

    static func intel(_ one: Record, _ handle: csh, _ bytes: [UInt8]) -> Instruction {
        var out = common(one, handle, bytes)
        guard let detail = one.pointee.detail else { return out }
        let intel = detail.pointee.x86
        let operands = list(intel.operands, of: cs_x86_op.self, count: intel.op_count)
        let id = one.pointee.id
        out.kind = kind(detail, isAlways: id == X86_INS_JMP.rawValue || id == X86_INS_LJMP.rawValue)
        if out.kind == .jump || out.kind == .conditionalJump || out.kind == .call {
            out.target = operands.last { $0.type == X86_OP_IMM }.map { UInt64(bitPattern: $0.imm) }
        }
        // `test` and a few more: a register whose use the tables leave open is a read one.
        for operand in operands where operand.type == X86_OP_REG && operand.access == 0 {
            add(name(handle, operand.reg.rawValue), to: &out.registersRead)
        }
        if let place = operands.first(where: { $0.type == X86_OP_MEM })?.mem {
            let memory = InstructionMemory(base: name(handle, place.base.rawValue), index: name(handle, place.index.rawValue),
                                           scale: Int(place.scale), distance: place.disp, segment: name(handle, place.segment.rawValue))
            out.memory = memory
            let distance = UInt64(bitPattern: place.disp)
            if memory.index == nil, memory.segment != "fs", memory.segment != "gs" {
                switch memory.base {
                case "rip": out.dataAddress = out.address &+ UInt64(bytes.count) &+ distance
                case "eip": out.dataAddress = (out.address &+ UInt64(bytes.count) &+ distance) & 0xffff_ffff
                case nil: out.dataAddress = distance
                default: break
                }
            }
        }
        return out
    }

    static func arm(_ one: Record, _ handle: csh, _ bytes: [UInt8]) -> Instruction {
        var out = common(one, handle, bytes)
        guard let detail = one.pointee.detail else { return out }
        let arm = detail.pointee.arm64
        let operands = list(arm.operands, of: cs_arm64_op.self, count: arm.op_count)
        let id = one.pointee.id
        let isPlain = id == ARM64_INS_B.rawValue && [ARM64_CC_INVALID, ARM64_CC_AL, ARM64_CC_NV].contains(arm.cc)
        let isThroughRegister = [ARM64_INS_BR, ARM64_INS_BRAA, ARM64_INS_BRAAZ, ARM64_INS_BRAB, ARM64_INS_BRABZ]
            .contains { $0.rawValue == id }
        out.kind = kind(detail, isAlways: isPlain || isThroughRegister)
        if id == ARM64_INS_BC.rawValue { out.kind = .conditionalJump }   // in no group
        if [ARM64_INS_ERET, ARM64_INS_ERETAA, ARM64_INS_ERETAB].contains(where: { $0.rawValue == id }) { out.kind = .return }
        // The last number, not the first: the first one of tbz is the bit.
        let number = operands.last { $0.type == ARM64_OP_IMM }.map { UInt64(bitPattern: $0.imm) }
        let at = operands.firstIndex { $0.type == ARM64_OP_MEM }
        switch out.kind {
        case .jump, .conditionalJump, .call: out.target = number
        default:
            let namesPlace = [ARM64_INS_ADR, ARM64_INS_ADRP, ARM64_INS_LDR, ARM64_INS_LDRSW, ARM64_INS_PRFM]
            if at == nil, namesPlace.contains(where: { $0.rawValue == id }) { out.dataAddress = number }
        }
        if let at {
            let operand = operands[at], place = operand.mem
            var memory = InstructionMemory(base: name(handle, place.base.rawValue), index: name(handle, place.index.rawValue),
                                           isIndexSigned: operand.ext == ARM64_EXT_SXTW, distance: Int64(place.disp))
            if operand.shift.type == ARM64_SFT_LSL, operand.shift.value < 8 { memory.scale = 1 << Int(operand.shift.value) }
            if arm.writeback { memory.writeBack = arm.post_index ? .after : .before }
            if memory.writeBack == .after, operands.indices.contains(at + 1) {   // `[x1], #8` and `[x1], x2`
                let step = operands[at + 1]
                if step.type == ARM64_OP_IMM { memory.distance = step.imm }
                if step.type == ARM64_OP_REG { memory.index = name(handle, step.reg.rawValue) }
            }
            out.memory = memory
        }
        settle(&out, id, operands, handle)
        return out
    }

    /// Where the C reader's tables are wrong or silent about registers.
    private static func settle(_ out: inout Instruction, _ id: UInt32, _ operands: [cs_arm64_op], _ handle: csh) {
        let registers = operands.filter { $0.type == ARM64_OP_REG }
        let names = registers.compactMap { name(handle, $0.reg.rawValue) }
        // They set the flags alone. The tables call their first register written and not read.
        if [ARM64_INS_CMP, ARM64_INS_CMN, ARM64_INS_TST].contains(where: { $0.rawValue == id }) {
            out.registersWritten.removeAll { $0 != "nzcv" }
            for one in names { add(one, to: &out.registersRead) }
        }
        if id == ARM64_INS_CBZ.rawValue || id == ARM64_INS_CBNZ.rawValue { out.registersRead.removeAll { $0 == "nzcv" } }
        if id == ARM64_INS_RET.rawValue, names.isEmpty { add("x30", to: &out.registersRead) }
        // Without a word on their use: read, but for the loads among them.
        guard registers.contains(where: { $0.access == 0 }) else { return }
        let loads = ["ldadd", "ldclr", "ldeor", "ldset", "ldsm", "ldum", "swp"].contains { out.mnemonic.hasPrefix($0) }
        let loadsOnly = ["ldraa", "ldrab", "ldlar", "ldg"].contains { out.mnemonic.hasPrefix($0) }
        let swaps = out.mnemonic.hasPrefix("casp") ? 2 : out.mnemonic.hasPrefix("cas") ? 1 : 0
        for (place, one) in registers.enumerated() where one.access == 0 {
            let register = name(handle, one.reg.rawValue)
            let isLast = place == registers.count - 1
            if (loads && isLast) || loadsOnly || place < swaps { add(register, to: &out.registersWritten) }
            if !(loads && isLast) && !loadsOnly { add(register, to: &out.registersRead) }
        }
    }

    private static func common(_ one: Record, _ handle: csh, _ bytes: [UInt8]) -> Instruction {
        var out = Instruction(address: one.pointee.address, bytes: bytes, mnemonic: text(one.pointee.mnemonic),
                              operands: text(one.pointee.op_str), kind: .other)
        // cs_regs has room for 64 on each side.
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 128) { room in
            guard let read = room.baseAddress else { return }
            room.initialize(repeating: 0)
            var reads: UInt8 = 0, writes: UInt8 = 0
            guard cs_regs_access(handle, one, read, &reads, read + 64, &writes) == CS_ERR_OK else { return }
            for i in 0 ..< min(Int(reads), 64) { add(name(handle, UInt32(room[i])), to: &out.registersRead) }
            for i in 0 ..< min(Int(writes), 64) { add(name(handle, UInt32(room[64 + i])), to: &out.registersWritten) }
        }
        return out
    }

    private static func kind(_ detail: UnsafeMutablePointer<cs_detail>, isAlways: Bool) -> InstructionKind {
        let groups = list(detail.pointee.groups, of: UInt8.self, count: detail.pointee.groups_count)
        func has(_ group: cs_group_type) -> Bool { groups.contains { UInt32($0) == group.rawValue } }
        if has(CS_GRP_CALL) { return .call }
        if has(CS_GRP_RET) || has(CS_GRP_IRET) { return .return }
        // `loop` is in the second group alone.
        if has(CS_GRP_JUMP) || has(CS_GRP_BRANCH_RELATIVE) { return isAlways ? .jump : .conditionalJump }
        return isAlways ? .jump : .other
    }

    /// The first `count` of a C array, which Swift sees as a tuple.
    private static func list<All, One>(_ all: All, of _: One.Type, count: UInt8) -> [One] {
        withUnsafeBytes(of: all) { Array($0.bindMemory(to: One.self).prefix(Int(count))) }
    }

    /// The text of a C array of characters, up to its first zero or its end.
    private static func text<All>(_ all: All) -> String {
        withUnsafeBytes(of: all) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func add(_ name: String?, to names: inout [String]) {
        if let name, !names.contains(name) { names.append(name) }
    }

    /// nil for "none". ARM's x29 and x30 by the names the operands have.
    private static func name(_ handle: csh, _ register: UInt32) -> String? {
        guard register != 0, let word = cs_reg_name(handle, register) else { return nil }
        switch String(cString: word) {
        case "fp": return "x29"
        case "lr": return "x30"
        case let other: return other
        }
    }
}
