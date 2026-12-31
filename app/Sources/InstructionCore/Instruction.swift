import Foundation

/// The processor whose instructions the bytes hold. arm64e is read as arm64 is: the signed forms are known in both.
public enum InstructionProcessor: String, CaseIterable, Equatable, Sendable {
    case arm64, arm64e, x86_64

    /// How far reading goes on behind bytes that are no instruction.
    var step: Int { self == .x86_64 ? 1 : 4 }
}

public enum InstructionKind: String, CaseIterable, Equatable, Sendable {
    case jump
    /// Goes on behind itself or jumps: also cbz, tbz, loop and xbegin.
    case conditionalJump
    case call
    /// Also the way back out of the system's own code (eret, iretq, sysret).
    case `return`
    case other
    /// Not an instruction: 4 bytes on ARM, 1 on Intel, or the 1 to 3 bytes left at the end on ARM.
    case unreadable
}

/// What an instruction reaches in memory, as far as it says so itself. The address is
/// `base + index * scale + distance`; with `.after` it is `base` alone, and the rest is added to `base` afterwards.
public struct InstructionMemory: Equatable, Sendable {
    public enum WriteBack: Equatable, Sendable { case none, before, after }

    public var base: String?
    public var index: String?
    public var scale: Int
    /// The index is 32 bits wide and has a sign (`w2, sxtw`).
    public var isIndexSigned: Bool
    public var distance: Int64
    public var writeBack: WriteBack
    /// Intel only. The start of `fs` or `gs` belongs to the address and is not in the instruction.
    public var segment: String?

    public init(base: String?, index: String? = nil, scale: Int = 1, isIndexSigned: Bool = false, distance: Int64 = 0,
                writeBack: WriteBack = .none, segment: String? = nil) {
        self.base = base
        self.index = index
        self.scale = scale
        self.isIndexSigned = isIndexSigned
        self.distance = distance
        self.writeBack = writeBack
        self.segment = segment
    }
}

/// One line of read code. Plain values: nothing of the reader behind it is left in here.
public struct Instruction: Equatable, Sendable {
    public var address: UInt64
    public var bytes: [UInt8]
    public var mnemonic: String
    public var operands: String
    public var kind: InstructionKind
    /// Where a jump or call goes, when the instruction itself says it.
    public var target: UInt64?
    /// The place in memory the instruction names without a register: adr, adrp (the page), a load of a constant beside
    /// the code, a distance from `rip`, a whole address. For a call through memory it is where the pointer lies.
    public var dataAddress: UInt64?
    /// By name as in `operands`, those not written there included (`rsp` of a push). A vector instruction with a
    /// length of its own (SVE) may lack some.
    public var registersRead: [String]
    public var registersWritten: [String]
    /// The first one; only Intel's string instructions have two.
    public var memory: InstructionMemory?

    public var length: Int { bytes.count }

    public init(address: UInt64, bytes: [UInt8], mnemonic: String, operands: String, kind: InstructionKind,
                target: UInt64? = nil, dataAddress: UInt64? = nil, registersRead: [String] = [],
                registersWritten: [String] = [], memory: InstructionMemory? = nil) {
        self.address = address
        self.bytes = bytes
        self.mnemonic = mnemonic
        self.operands = operands
        self.kind = kind
        self.target = target
        self.dataAddress = dataAddress
        self.registersRead = registersRead
        self.registersWritten = registersWritten
        self.memory = memory
    }
}
