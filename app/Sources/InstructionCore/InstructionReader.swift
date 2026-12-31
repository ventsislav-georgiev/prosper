internal import CCapstone
import Foundation

public enum InstructionRefusal: Error, Equatable, Sendable {
    case tooManyBytes
    /// `stop` said so. What was read until then is dropped.
    case stopped
    /// No memory for the reader.
    case unavailable
}

/// #3405: bytes in, instructions out. It opens no program and reads nothing but the bytes it is handed.
public enum InstructionReader {
    public static let mostBytes = 65_536
    /// `stop` is asked before each block of so many instructions.
    static let block = 1024

    /// The lengths always add up to `bytes.count`. Safe on any thread: each call makes a handle of its own and gives it
    /// back. A handle keeps the state of the last instruction, so two threads can not share one, and making one takes
    /// less than a microsecond.
    public static func read(_ bytes: [UInt8], at address: UInt64, as processor: InstructionProcessor,
                            stop: () -> Bool = { false }) throws(InstructionRefusal) -> [Instruction] {
        guard bytes.count <= mostBytes else { throw .tooManyBytes }
        guard !bytes.isEmpty else { return [] }
        var handle: csh = 0
        let isIntel = processor == .x86_64
        guard cs_open(isIntel ? CS_ARCH_X86 : CS_ARCH_ARM64, isIntel ? CS_MODE_64 : CS_MODE_LITTLE_ENDIAN, &handle) == CS_ERR_OK else {
            throw .unavailable
        }
        defer { cs_close(&handle) }
        guard cs_option(handle, CS_OPT_DETAIL, Int(CS_OPT_ON.rawValue)) == CS_ERR_OK, let one = cs_malloc(handle) else {
            throw .unavailable
        }
        defer { cs_free(one, 1) }
        let found = bytes.withUnsafeBufferPointer { all -> [Instruction]? in
            guard let start = all.baseAddress else { return [] }
            var out: [Instruction] = []
            out.reserveCapacity(all.count / 4 + 1)
            var offset = 0
            while offset < all.count {
                if out.count % block == 0, stop() { return nil }
                var code: UnsafePointer<UInt8>? = start + offset
                var left = all.count - offset
                let here = address &+ UInt64(offset)
                var next = here
                let isRead = cs_disasm_iter(handle, &code, &left, &next, one)
                let size = Int(one.pointee.size)
                if isRead, size > 0, size <= all.count - offset {
                    let piece = Array(all[offset ..< offset + size])
                    out.append(isIntel ? InstructionParts.intel(one, handle, piece) : InstructionParts.arm(one, handle, piece))
                    offset += size
                } else {
                    let piece = Array(all[offset ..< min(offset + processor.step, all.count)])
                    out.append(unreadable(piece, at: here))
                    offset += piece.count
                }
            }
            return out
        }
        guard let found else { throw .stopped }
        return found
    }

    private static func unreadable(_ piece: [UInt8], at address: UInt64) -> Instruction {
        let isWord = piece.count == 4
        let digits = (isWord ? piece.reversed() : piece).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }
        return Instruction(address: address, bytes: piece, mnemonic: isWord ? ".long" : ".byte",
                           operands: isWord ? "0x" + digits.joined() : digits.map { "0x" + $0 }.joined(separator: ", "),
                           kind: .unreadable)
    }
}
