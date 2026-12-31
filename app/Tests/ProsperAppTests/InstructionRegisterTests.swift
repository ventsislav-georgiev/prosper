import InstructionCore
import XCTest

/// #3405: "what changes x0" is answered from these two lists. The C reader's tables are wrong for some of them.
final class InstructionRegisterTests: XCTestCase {
    private func check(_ bytes: [UInt8], _ processor: InstructionProcessor, _ mnemonic: String, _ read: Set<String>, _ written: Set<String>,
                       line: UInt = #line) throws {
        let one = try InstructionReaderTests.one(bytes, processor, line: line)
        XCTAssertEqual(one.mnemonic, mnemonic, line: line)
        XCTAssertEqual(Set(one.registersRead), read, "\(mnemonic) reads", line: line)
        XCTAssertEqual(Set(one.registersWritten), written, "\(mnemonic) writes", line: line)
    }

    func testARM() throws {
        let rows: [(UInt32, String, Set<String>, Set<String>)] = [
            (0x9100_4000, "add", ["x0"], ["x0"]), (0xb000_0000, "adrp", [], ["x0"]),
            (0xa9bf_7bfd, "stp", ["x29", "x30", "sp"], ["sp"]), (0xf840_8420, "ldr", ["x1"], ["x0", "x1"]),
            (0xf862_7820, "ldr", ["x1", "x2"], ["x0"]), (0x9400_0002, "bl", [], ["x30"]), (0xd63f_0100, "blr", ["x8"], ["x30"]),
            (0x5400_0040, "b.eq", ["nzcv"], []), (0xd503_237f, "pacibsp", ["sp", "x30"], ["x30"]),
            (0xd65f_0fff, "retab", ["sp", "x30"], []), (0xd71f_0a11, "braa", ["x16", "x17"], []),
        ]
        for (word, mnemonic, read, written) in rows { try check(InstructionReaderTests.arm(word), .arm64e, mnemonic, read, written) }
    }

    func testWhatTheTablesGetWrongOnARM() throws {
        let rows: [(UInt32, String, Set<String>, Set<String>)] = [
            (0xeb01_001f, "cmp", ["x0", "x1"], ["nzcv"]), (0xf100_041f, "cmp", ["x0"], ["nzcv"]),
            (0xb400_0040, "cbz", ["x0"], []), (0xd65f_03c0, "ret", ["x30"], []),
            (0xf820_0420, "ldraa", ["x1"], ["x0"]), (0xf820_1c20, "ldraa", ["x1"], ["x0", "x1"]),
            (0xf8e1_0020, "ldaddal", ["x1"], ["x0"]), (0xc8a0_7c41, "cas", ["x0", "x1", "x2"], ["x0"]),
            (0x0820_7c82, "casp", ["w0", "w1", "w2", "w3", "x4"], ["w0", "w1"]),
        ]
        for (word, mnemonic, read, written) in rows { try check(InstructionReaderTests.arm(word), .arm64e, mnemonic, read, written) }
    }

    func testIntel() throws {
        let rows: [(String, String, Set<String>, Set<String>)] = [
            ("4801c3", "add", ["rax", "rbx"], ["rbx", "rflags"]), ("50", "push", ["rax", "rsp"], ["rsp"]),
            ("85c0", "test", ["eax"], ["rflags"]), ("488b4508", "mov", ["rbp"], ["rax"]), ("7402", "je", ["rflags"], []),
            ("e302", "jrcxz", ["rcx"], []), ("ffd0", "call", ["rax", "rsp"], ["rsp"]), ("c3", "ret", ["rsp"], ["rsp"]),
        ]
        for (hex, mnemonic, read, written) in rows { try check(InstructionReaderTests.intel(hex), .x86_64, mnemonic, read, written) }
    }
}
