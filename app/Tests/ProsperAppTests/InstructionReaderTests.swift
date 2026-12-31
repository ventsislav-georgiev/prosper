import Foundation
import InstructionCore
import os
import XCTest

/// #3405: bytes with known answers. The first one lies at 0x100000000 where nothing else is said.
final class InstructionReaderTests: XCTestCase {
    static let start: UInt64 = 0x1_0000_0000

    static func arm(_ words: UInt32...) -> [UInt8] { words.flatMap { word in (0 ..< 4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } } }

    static func intel(_ hex: String) -> [UInt8] {
        let digits = Array(hex.filter { $0 != " " })
        return stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0 ... $0 + 1]), radix: 16) }
    }

    /// The one instruction these bytes hold.
    static func one(_ bytes: [UInt8], _ processor: InstructionProcessor = .arm64, at address: UInt64 = start,
                    file: StaticString = #filePath, line: UInt = #line) throws -> Instruction {
        let all = try InstructionReader.read(bytes, at: address, as: processor)
        XCTAssertEqual(all.count, 1, file: file, line: line)
        return try XCTUnwrap(all.first, file: file, line: line)
    }

    private func text(_ all: [Instruction]) -> [String] { all.map { $0.operands.isEmpty ? $0.mnemonic : $0.mnemonic + " " + $0.operands } }

    // MARK: ARM

    func testAFunctionsStartOnARM() throws {
        let all = try InstructionReader.read(Self.arm(0xd503_237f, 0xa9bf_7bfd, 0x9100_03fd, 0xb000_0000, 0x9100_4000), at: Self.start, as: .arm64e)
        XCTAssertEqual(text(all), ["pacibsp", "stp x29, x30, [sp, #-0x10]!", "mov x29, sp", "adrp x0, #0x100001000", "add x0, x0, #0x10"])
        XCTAssertEqual(all.map(\.address), (0 ..< 5).map { Self.start + $0 * 4 })
        XCTAssertEqual(all.map(\.length), [4, 4, 4, 4, 4])
        XCTAssertEqual(all.map(\.kind), [.other, .other, .other, .other, .other])
        XCTAssertEqual(all.map(\.dataAddress), [nil, nil, nil, 0x1_0000_1000 + 0, nil], "the page of adrp")
        XCTAssertEqual(all.map(\.target), [nil, nil, nil, nil, nil])
        XCTAssertEqual(all.first?.bytes, [0x7f, 0x23, 0x03, 0xd5])
    }

    func testWhereARMJumps() throws {
        let rows: [(UInt32, String, InstructionKind, UInt64?)] = [
            (0x1400_0002, "b", .jump, 0x1_0000_0008), (0x9400_0002, "bl", .call, 0x1_0000_0008),
            (0x97ff_ffff, "bl", .call, 0xffff_fffc), (0x5400_0040, "b.eq", .conditionalJump, 0x1_0000_0008),
            (0x5400_004e, "b.al", .jump, 0x1_0000_0008), (0x5400_0050, "bc.eq", .conditionalJump, 0x1_0000_0008),
            (0xb400_0040, "cbz", .conditionalJump, 0x1_0000_0008), (0xb500_0040, "cbnz", .conditionalJump, 0x1_0000_0008),
            (0xb7f8_0040, "tbnz", .conditionalJump, 0x1_0000_0008), (0x3607_ffe0, "tbz", .conditionalJump, 0xffff_fffc),
            (0xd61f_0200, "br", .jump, nil), (0xd63f_0100, "blr", .call, nil), (0xd65f_03c0, "ret", .return, nil),
            (0xd71f_0a11, "braa", .jump, nil), (0xd61f_0a1f, "braaz", .jump, nil), (0xd73f_0911, "blraa", .call, nil),
            (0xd63f_0a1f, "blraaz", .call, nil), (0xd65f_0bff, "retaa", .return, nil), (0xd65f_0fff, "retab", .return, nil),
            (0xd69f_03e0, "eret", .return, nil), (0xd400_0001, "svc", .other, nil), (0xd503_201f, "nop", .other, nil),
        ]
        for processor in [InstructionProcessor.arm64, .arm64e] {
            for (word, mnemonic, kind, target) in rows {
                let one = try Self.one(Self.arm(word), processor)
                XCTAssertEqual(one.mnemonic, mnemonic)
                XCTAssertEqual(one.kind, kind, mnemonic)
                XCTAssertEqual(one.target, target, mnemonic)
                XCTAssertNil(one.dataAddress, mnemonic)
            }
        }
    }

    func testEachDistanceFormOfALoadOnARM() throws {
        let rows: [(UInt32, String, InstructionMemory)] = [
            (0xf940_0420, "x0, [x1, #8]", .init(base: "x1", distance: 8)),
            (0xf840_8c20, "x0, [x1, #8]!", .init(base: "x1", distance: 8, writeBack: .before)),
            (0xf85f_8c20, "x0, [x1, #-8]!", .init(base: "x1", distance: -8, writeBack: .before)),
            (0xf840_8420, "x0, [x1], #8", .init(base: "x1", distance: 8, writeBack: .after)),
            (0xf862_7820, "x0, [x1, x2, lsl #3]", .init(base: "x1", index: "x2", scale: 8)),
            (0xf862_d820, "x0, [x1, w2, sxtw #3]", .init(base: "x1", index: "w2", scale: 8, isIndexSigned: true)),
            (0xf862_4820, "x0, [x1, w2, uxtw]", .init(base: "x1", index: "w2")),
            (0xf820_1c20, "x0, [x1, #8]!", .init(base: "x1", distance: 8, writeBack: .before)),   // ldraa
            (0x0cc2_7000, "{v0.8b}, [x0], x2", .init(base: "x0", index: "x2", writeBack: .after)),   // ld1
        ]
        for (word, operands, memory) in rows {
            let one = try Self.one(Self.arm(word), .arm64e)
            XCTAssertEqual(one.operands, operands)
            XCTAssertEqual(one.memory, memory, operands)
            XCTAssertNil(one.dataAddress, operands)
        }
        for (word, mnemonic) in [(0x5800_0040, "ldr"), (0x9800_0040, "ldrsw"), (0xd800_0040, "prfm"), (0x1000_0040, "adr")] as [(UInt32, String)] {
            let one = try Self.one(Self.arm(word))
            XCTAssertEqual(one.mnemonic, mnemonic)
            XCTAssertEqual(one.dataAddress, 0x1_0000_0008, mnemonic)
            XCTAssertNil(one.memory, mnemonic)
            XCTAssertNil(one.target, mnemonic)
        }
    }

    func testAnUndefinedWordAndAnEndInTheMiddleOnARM() throws {
        let all = try InstructionReader.read(Self.arm(0xd503_201f, 0xffff_fffe, 0xd65f_03c0) + [0x1f, 0x20], at: Self.start, as: .arm64)
        XCTAssertEqual(text(all), ["nop", ".long 0xfffffffe", "ret", ".byte 0x1f, 0x20"])
        XCTAssertEqual(all.map(\.kind), [.other, .unreadable, .return, .unreadable])
        XCTAssertEqual(all.map(\.length), [4, 4, 4, 2])
        XCTAssertEqual(all.last?.address, Self.start + 12)
    }

    // MARK: Intel

    func testEachLengthOnIntel() throws {
        let rows = ["90", "31c0", "4889e5", "488b4508", "48894424f8", "8b0510000000", "488d0510000000", "648b042530000000",
                    "64488b042528000000", "48b8efcdab8967452301", "48c7051000000001000000", "48c784240001000001000000",
                    "666666662e0f1f840000000000", "66666666662e0f1f840000000000", "6666666666662e0f1f840000000000"].map(Self.intel)
        XCTAssertEqual(rows.map(\.count), Array(1 ... 15))
        for bytes in rows {
            let one = try Self.one(bytes, .x86_64)
            XCTAssertEqual(one.bytes, bytes)
            XCTAssertEqual(one.kind, .other)
        }
        let all = try InstructionReader.read(rows.flatMap { $0 }, at: Self.start, as: .x86_64)
        XCTAssertEqual(all.map(\.length), Array(1 ... 15), "one behind the other")
    }

    func testWhereIntelJumps() throws {
        let rows: [(String, String, InstructionKind, UInt64?)] = [
            ("eb02", "jmp 0x100000004", .jump, 0x1_0000_0004), ("e9fbffffff", "jmp 0x100000000", .jump, 0x1_0000_0000),
            ("7402", "je 0x100000004", .conditionalJump, 0x1_0000_0004), ("0f8400010000", "je 0x100000106", .conditionalJump, 0x1_0000_0106),
            ("e302", "jrcxz 0x100000004", .conditionalJump, 0x1_0000_0004), ("e202", "loop 0x100000004", .conditionalJump, 0x1_0000_0004),
            ("e800010000", "call 0x100000105", .call, 0x1_0000_0105), ("ffd0", "call rax", .call, nil), ("ffe0", "jmp rax", .jump, nil),
            ("c3", "ret", .return, nil), ("c20800", "ret 8", .return, nil), ("48cf", "iretq", .return, nil),
            ("0f05", "syscall", .other, nil), ("48b8efcdab8967452301", "movabs rax, 0x123456789abcdef", .other, nil),
        ]
        for (hex, words, kind, target) in rows {
            let one = try Self.one(Self.intel(hex), .x86_64)
            XCTAssertEqual(text([one]), [words])
            XCTAssertEqual(one.kind, kind, words)
            XCTAssertEqual(one.target, target, words)
        }
    }

    func testMemoryOnIntel() throws {
        let call = try Self.one(Self.intel("ff1510000000"), .x86_64)
        XCTAssertEqual(text([call]), ["call qword ptr [rip + 0x10]"])
        XCTAssertEqual(call.kind, .call)
        XCTAssertNil(call.target, "it goes where the pointer says")
        XCTAssertEqual(call.dataAddress, 0x1_0000_0016, "the pointer lies here, counted from the end of the call")
        XCTAssertEqual(call.memory, .init(base: "rip", distance: 16))
        let indexed = try Self.one(Self.intel("488b448810"), .x86_64)
        XCTAssertEqual(indexed.memory, .init(base: "rax", index: "rcx", scale: 4, distance: 16))
        XCTAssertNil(indexed.dataAddress)
        XCTAssertEqual(try Self.one(Self.intel("48894424f8"), .x86_64).memory, .init(base: "rsp", distance: -8))
        let own = try Self.one(Self.intel("648b042530000000"), .x86_64)
        XCTAssertEqual(own.memory, .init(base: nil, distance: 0x30, segment: "fs"))
        XCTAssertNil(own.dataAddress, "the start of fs is not in the instruction")
        XCTAssertEqual(try Self.one(Self.intel("488b0425f8ffffff"), .x86_64).dataAddress, 0xffff_ffff_ffff_fff8)
    }

    func testWhatIsNoInstructionOnIntel() throws {
        let endless = try InstructionReader.read([UInt8](repeating: 0x66, count: 40), at: Self.start, as: .x86_64)
        XCTAssertEqual(endless.map(\.length), [Int](repeating: 1, count: 40))
        XCTAssertEqual(Set(endless.map(\.kind)), [.unreadable])
        XCTAssertEqual(endless.first.map { text([$0]) }, [".byte 0x66"])
        let all = try InstructionReader.read(Self.intel("06 90 e801"), at: Self.start, as: .x86_64)
        XCTAssertEqual(all.map(\.kind), [.unreadable, .other, .unreadable, .unreadable], "push es is gone in 64 bits; the call has no end")
        XCTAssertEqual(all.map(\.address), (0 ..< 4).map { Self.start + $0 })
    }

    // MARK: Edges

    func testNoBytesAndTheEndOfTheAddresses() throws {
        for processor in InstructionProcessor.allCases { XCTAssertEqual(try InstructionReader.read([], at: .max, as: processor), []) }
        let arm = try InstructionReader.read(Self.arm(0x1400_0002, 0xffff_fffe, 0xd65f_03c0), at: .max - 3, as: .arm64)
        XCTAssertEqual(arm.map(\.address), [.max - 3, 0, 4])
        XCTAssertEqual(arm.first?.target, 4)
        let intel = try InstructionReader.read(Self.intel("eb02 06 ff1510000000"), at: .max - 1, as: .x86_64)
        XCTAssertEqual(intel.map(\.address), [.max - 1, 0, 1])
        XCTAssertEqual(intel.first?.target, 2)
        XCTAssertEqual(try Self.one(Self.intel("ff1510000000"), .x86_64, at: .max).dataAddress, 21)
    }

    func testTheMostBytesAndOneMore() throws {
        let most = [UInt8](repeating: 0x90, count: InstructionReader.mostBytes)
        XCTAssertEqual(most.count, 65_536)
        XCTAssertEqual(try InstructionReader.read(most, at: 0, as: .x86_64).count, 65_536)
        XCTAssertThrowsError(try InstructionReader.read(most + [0x90], at: 0, as: .x86_64)) { XCTAssertEqual($0 as? InstructionRefusal, .tooManyBytes) }
    }

    func testStopIsAskedBeforeEachBlock() throws {
        let bytes = [UInt8](repeating: 0x90, count: 3000)
        var asked = 0
        XCTAssertEqual(try InstructionReader.read(bytes, at: 0, as: .x86_64, stop: { asked += 1; return false }).count, 3000)
        XCTAssertEqual(asked, 3)
        asked = 0
        XCTAssertThrowsError(try InstructionReader.read(bytes, at: 0, as: .x86_64, stop: { asked += 1; return asked == 2 })) {
            XCTAssertEqual($0 as? InstructionRefusal, .stopped)
        }
        XCTAssertEqual(asked, 2, "nothing is read behind the yes")
    }

    // MARK: A stranger's bytes

    private struct Dice {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
        mutating func bytes(_ count: Int) -> [UInt8] { (0 ..< count).map { _ in UInt8(truncatingIfNeeded: next() >> 23) } }
    }

    func testTheLengthsOfAnyBytesAddUp() throws {
        for (seed, processor) in InstructionProcessor.allCases.enumerated() {
            var dice = Dice(state: UInt64(3405 + seed)), read = 0, unreadable = 0
            for round in 0 ..< 3000 {
                let bytes = dice.bytes(Int(dice.next() % 49)), address = dice.next()
                let all = try InstructionReader.read(bytes, at: address, as: processor)
                var next = address
                for one in all {
                    guard one.address == next, (1 ... 15).contains(one.length) else { return XCTFail("\(processor) round \(round): \(one)") }
                    next &+= UInt64(one.length)
                    if one.kind == .unreadable { unreadable += 1 } else { read += 1 }
                }
                guard all.flatMap(\.bytes) == bytes else { return XCTFail("\(processor) round \(round): \(bytes)") }
            }
            XCTAssertGreaterThan(read, 3000, "\(processor)")
            XCTAssertGreaterThan(unreadable, 3000, "\(processor)")
        }
    }

    func testEightThreadsAtOnceReadTheSame() throws {
        var dice = Dice(state: 8)
        let bytes = dice.bytes(2000)
        let expected = try InstructionProcessor.allCases.map { try InstructionReader.read(bytes, at: Self.start, as: $0) }
        let same = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for round in 0 ..< 6 {
                let which = (thread + round) % InstructionProcessor.allCases.count
                let got = try? InstructionReader.read(bytes, at: Self.start, as: InstructionProcessor.allCases[which])
                if got == expected[which] { same.withLock { $0 += 1 } }
            }
        }
        XCTAssertEqual(same.withLock { $0 }, 48)
    }

    /// A handle or a record kept each time would be over 8 MB here.
    func testTheReadersMemoryIsGivenBack() throws {
        func inUse() -> Int {
            var numbers = malloc_statistics_t()
            malloc_zone_statistics(nil, &numbers)
            return Int(numbers.size_in_use)
        }
        func rounds(_ count: Int) {
            for _ in 0 ..< count {
                autoreleasepool {
                    _ = try? InstructionReader.read([0x1f, 0x20, 0x03, 0xd5], at: 0, as: .arm64)
                    _ = try? InstructionReader.read([0x90], at: 0, as: .x86_64)
                    _ = try? InstructionReader.read([0x90], at: 0, as: .x86_64, stop: { true })
                }
            }
        }
        rounds(50)
        let before = inUse()
        rounds(2000)
        XCTAssertLessThan(inUse() - before, 4_000_000)
    }
}
