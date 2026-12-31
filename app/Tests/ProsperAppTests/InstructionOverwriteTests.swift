import Foundation
import InstructionCore
import InstructionEncoderCore
import XCTest

/// #3413: "switch off", "return at once" and what a line loses. Values alone: nothing is written.
final class InstructionOverwriteTests: XCTestCase {
    private static let start = InstructionReaderTests.start

    private func old(_ bytes: [UInt8], _ processor: InstructionProcessor) throws -> [Instruction] {
        try InstructionReader.read(bytes, at: Self.start, as: processor)
    }

    private func refusal(_ body: () throws -> InstructionOverwrite) -> InstructionOverwriteRefusal? {
        do {
            _ = try body()
            return nil
        } catch { return error as? InstructionOverwriteRefusal }
    }

    // MARK: Bytes that do nothing

    func testEachLengthOnIntelIsOneInstruction() throws {
        for count in 1 ... 15 {
            let bytes = try XCTUnwrap(InstructionBytes.doNothing(count, as: .x86_64))
            XCTAssertEqual(bytes.count, count)
            let one = try InstructionReaderTests.one(bytes, .x86_64)
            XCTAssertEqual(one.mnemonic, "nop", "\(count)")
            XCTAssertEqual(one.registersWritten, [], "\(count)")
        }
        XCTAssertEqual(InstructionBytes.doNothing(1, as: .x86_64), [0x90])
        XCTAssertEqual(InstructionBytes.doNothing(9, as: .x86_64), InstructionReaderTests.intel("660f1f840000000000"))
        for count in [16, 31, 100] {
            let all = try InstructionReader.read(XCTUnwrap(InstructionBytes.doNothing(count, as: .x86_64)), at: 0, as: .x86_64)
            XCTAssertEqual(all.map(\.length).reduce(0, +), count)
            XCTAssertEqual(all.count, (count + 14) / 15)
            XCTAssertEqual(Set(all.map(\.mnemonic)), ["nop"])
        }
    }

    func testLengthsOnARM() throws {
        for processor in [InstructionProcessor.arm64, .arm64e] {
            XCTAssertEqual(InstructionBytes.doNothing(8, as: processor), InstructionReaderTests.arm(0xd503_201f, 0xd503_201f))
            for count in [-4, 0, 1, 2, 3, 5, InstructionReader.mostBytes + 4] { XCTAssertNil(InstructionBytes.doNothing(count, as: processor), "\(count)") }
        }
        XCTAssertEqual(InstructionBytes.doNothing(InstructionReader.mostBytes, as: .arm64)?.count, 65_536)
        for count in [Int.min, 0, InstructionReader.mostBytes + 1, .max] { XCTAssertNil(InstructionBytes.doNothing(count, as: .x86_64), "\(count)") }
    }

    func testReturnAtOnce() throws {
        XCTAssertEqual(InstructionBytes.returnAtOnce(as: .arm64), [0xc0, 0x03, 0x5f, 0xd6])
        XCTAssertEqual(InstructionBytes.returnAtOnce(as: .arm64e), [0xc0, 0x03, 0x5f, 0xd6])
        XCTAssertEqual(InstructionBytes.returnAtOnce(as: .x86_64), [0xc3])
        // push rbp; mov rbp, rsp
        let one = try InstructionOverwrite.returnAtOnce(at: Self.start + 1, over: old(InstructionReaderTests.intel("55 4889e5"), .x86_64), as: .x86_64)
        XCTAssertEqual(one.bytes, [0xc3, 0x66, 0x90])
        XCTAssertEqual(one.expected, [0x48, 0x89, 0xe5])
        XCTAssertEqual(one.cut, Self.start + 1)
        XCTAssertEqual(one.whole, [])
        XCTAssertEqual(one.filled, 2)
    }

    // MARK: What the line loses

    /// push rbp; mov rbp, rsp; mov eax, [rip + 0x10]; ret
    private static let intel = InstructionReaderTests.intel("55 4889e5 8b0510000000 c3")

    func testWholeCutAndFilledOnIntel() throws {
        let old = try old(Self.intel, .x86_64), start = Self.start
        func row(_ count: Int, at offset: UInt64, _ whole: [UInt64], _ cut: UInt64?, _ filled: Int, line: UInt = #line) throws {
            let one = try InstructionOverwrite([UInt8](repeating: 0xcc, count: count), at: start + offset, over: old, as: .x86_64)
            XCTAssertEqual(one.whole, whole.map { start + $0 }, line: line)
            XCTAssertEqual(one.cut, cut.map { start + $0 }, line: line)
            XCTAssertEqual(one.filled, filled, line: line)
            XCTAssertEqual(one.address, start + offset, line: line)
            XCTAssertEqual(one.bytes.count, count + filled, line: line)
            XCTAssertEqual(one.expected, Array(Self.intel.dropFirst(Int(offset)).prefix(count + filled)), line: line)
            XCTAssertEqual(Array(one.bytes.prefix(count)), [UInt8](repeating: 0xcc, count: count), line: line)
            if filled > 0 { XCTAssertEqual(Array(one.bytes.dropFirst(count)), InstructionBytes.doNothing(filled, as: .x86_64), line: line) }
        }
        try row(1, at: 0, [0], nil, 0)
        try row(2, at: 0, [0], 1, 2)
        try row(4, at: 0, [0, 1], nil, 0)
        try row(5, at: 0, [0, 1], 4, 5)
        try row(3, at: 1, [1], nil, 0)
        try row(11, at: 0, [0, 1, 4, 10], nil, 0)
    }

    func testOnARMNothingIsCut() throws {
        let old = try old(InstructionReaderTests.arm(0x9100_4000, 0xd65f_03c0), .arm64)
        let one = try InstructionOverwrite(InstructionEncoder.encode("mov w0, #100", at: Self.start), at: Self.start, over: old, as: .arm64)
        XCTAssertEqual(one.whole, [Self.start])
        XCTAssertNil(one.cut)
        XCTAssertEqual(one.filled, 0)
        XCTAssertEqual(one.warnings, [])
        XCTAssertEqual(one.expected, [0x00, 0x40, 0x00, 0x91])
    }

    func testRefusals() throws {
        let arm = try old(InstructionReaderTests.arm(0x9100_4000, 0xd65f_03c0), .arm64), intel = try old(Self.intel, .x86_64), start = Self.start
        XCTAssertEqual(refusal { try .switchOff(6, at: start, over: arm, as: .arm64) }, .notWholeInstructions)
        XCTAssertEqual(refusal { try .switchOff(4, at: start + 2, over: arm, as: .arm64e) }, .notWholeInstructions)
        XCTAssertEqual(refusal { try .init([1, 2, 3], at: start, over: arm, as: .arm64) }, .notWholeInstructions)
        XCTAssertEqual(refusal { try .switchOff(0, at: start, over: arm, as: .arm64) }, .length)
        XCTAssertEqual(refusal { try .switchOff(InstructionReader.mostBytes + 1, at: start, over: intel, as: .x86_64) }, .length)
        XCTAssertEqual(refusal { try .init([], at: start, over: intel, as: .x86_64) }, .length)
        XCTAssertEqual(refusal { try .switchOff(12, at: start, over: arm, as: .arm64) }, .oldNotKnown, "one more than is known")
        XCTAssertEqual(refusal { try .switchOff(12, at: start, over: intel, as: .x86_64) }, .oldNotKnown)
        XCTAssertEqual(refusal { try .switchOff(1, at: start + 2, over: intel, as: .x86_64) }, .oldNotKnown, "in the middle of one")
        XCTAssertEqual(refusal { try .switchOff(4, at: start, over: [], as: .arm64) }, .oldNotKnown)
        XCTAssertEqual(refusal { try .switchOff(5, at: start, over: [intel[0], intel[2]], as: .x86_64) }, .oldNotKnown, "a gap")
        // Two bytes left at the end of what was read.
        let short = try old([0x1f, 0x20], .arm64)
        XCTAssertEqual(refusal { try .switchOff(4, at: start, over: short, as: .arm64) }, .oldNotKnown)
    }

    func testWarnings() throws {
        let start = Self.start
        // add; b.eq to the ret; data; ret
        let arm = try old(InstructionReaderTests.arm(0x9100_4000, 0x5400_0040, 0xffff_fffe, 0xd65f_03c0), .arm64)
        let all = try InstructionOverwrite.switchOff(16, at: start, over: arm, as: .arm64, jumpTargets: [start])
        XCTAssertEqual(all.bytes, InstructionReaderTests.arm(0xd503_201f, 0xd503_201f, 0xd503_201f, 0xd503_201f))
        XCTAssertEqual(all.warnings, [.isJumpTarget(start), .isUnreadable(start + 8), .isReturn(start + 12), .isJumpTarget(start + 12)])
        XCTAssertEqual(try InstructionOverwrite.switchOff(4, at: start, over: arm, as: .arm64).warnings, [])
        XCTAssertEqual(try InstructionOverwrite.switchOff(4, at: start + 12, over: arm, as: .arm64).warnings,
                       [.isReturn(start + 12), .isJumpTarget(start + 12)], "the jump lies before the range")
        // Into the middle of one, and one that is only cut.
        let intel = try old(Self.intel, .x86_64)
        XCTAssertEqual(try InstructionOverwrite.switchOff(2, at: start, over: intel, as: .x86_64, jumpTargets: [start + 3, start + 4]).warnings,
                       [.isJumpTarget(start + 1)])
    }

    func testAtTheEndOfTheAddresses() throws {
        let old = try InstructionReader.read(InstructionReaderTests.arm(0xd503_201f, 0xd65f_03c0), at: .max - 3, as: .arm64)
        let one = try InstructionOverwrite.switchOff(8, at: .max - 3, over: old, as: .arm64)
        XCTAssertEqual(one.whole, [.max - 3, 0])
        XCTAssertEqual(one.warnings, [.isReturn(0)])
    }
}
