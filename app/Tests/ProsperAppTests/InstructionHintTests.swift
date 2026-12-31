import Foundation
import InstructionCore
@testable import InstructionLines
import ProcessMemoryCore
import XCTest

/// #3412: what stands beside a line. Code lies at `start`, data one page behind it.
final class InstructionHintTests: XCTestCase {
    private let start = LineRig.start
    private let data = LineRig.start + 0x1000
    private let adrp: UInt32 = 0xb000_0000             // adrp x0, the page of the data
    private let nop = LineRig.nop
    private func intel(_ hex: String) -> [UInt8] { InstructionReaderTests.intel(hex) }

    private func memory(_ code: [UInt8], _ data: [UInt8] = [], _ processor: InstructionProcessor = .arm64) -> LineMemory {
        LineMemory([.init(start: start, bytes: code, processor: processor),
                    .init(start: self.data, bytes: data + [UInt8](repeating: 0, count: 256 - data.count), processor: processor)])
    }

    private func lines(_ memory: LineMemory, _ names: LineNames? = nil, _ stopped: CodeStop? = nil, from: UInt64? = nil) -> [CodeLine] {
        var pages = CodePages()
        return pages.page(from: from ?? start, count: 20, memory: memory, names: names, stopped: stopped).lines
    }

    private func hints(_ words: [UInt32], _ data: [UInt8] = [], _ names: LineNames? = nil, _ stopped: CodeStop? = nil) -> [String?] {
        lines(memory(LineRig.arm(words), data), names, stopped).prefix(words.count).map { $0.hint?.text }
    }

    // MARK: Pairs

    func testAnAddressMadeInTwoStepsStandsAtTheSecond() {
        let number = LineRig.number(0x1234_5678_9abc_def0)
        let rows: [(String, [UInt32], String)] = [
            ("add", [adrp, 0x9100_4000], "0x100001010: \"hello\""),
            ("add to another register", [adrp, 0x9100_4001], "0x100001010: \"hello\""),
            ("add, moved by 12", [adrp, 0x9140_0401], "0x100002000"),
            ("ldr", [adrp, 0xf940_0401], "0x100001008: 1311768467463790320 (0x123456789abcdef0)"),
            ("ldr w", [adrp, 0xb940_0801], "0x100001008: 2596069104 (0x9abcdef0, -1698898192)"),
            ("str", [adrp, 0xb900_0801], "0x100001008: 2596069104 (0x9abcdef0, -1698898192)"),
            ("ldr with a step behind it", [adrp, 0xf840_8401], "0x100001000: 7 "),
            ("one between", [adrp, nop, 0x9100_4000], "0x100001010: \"hello\""),
            ("two between", [adrp, nop, 0xaa02_03e1, 0x9100_4000], "0x100001010: \"hello\""),
        ]
        for (name, words, wanted) in rows {
            let all = hints(words, [7, 0, 0, 0, 0, 0, 0, 0] + number + Array("hello".utf8))
            XCTAssertEqual(all.last, .some(.some(wanted.trimmingCharacters(in: .whitespaces))), name)
            XCTAssertEqual(all.dropLast().compactMap { $0 }, [], name)
        }
    }

    func testWhatIsNoPair() {
        let rows: [(String, [UInt32])] = [
            ("three between", [adrp, nop, nop, nop, 0x9100_4000]),
            ("a jump between", [adrp, 0x1400_0001, 0x9100_4000]),
            ("a call between", [adrp, 0x9400_0040, 0x9100_4000]),
            ("a jump on a condition between", [adrp, 0xb400_0042, 0x9100_4000]),
            ("the register is written", [adrp, 0xaa01_03e0, 0x9100_4000]),
            ("half of the register is written", [adrp, 0x2a01_03e0, 0x9100_4000]),
            ("another register", [adrp, 0x9100_4021]),
            ("no instruction between", [adrp, 0xffff_fffe, 0x9100_4000]),
            ("somebody jumps to the second", [adrp, nop, 0x9100_4000, 0x17ff_ffff]),
            ("somebody jumps between", [adrp, nop, 0x9100_4000, 0x17ff_fffe]),
            ("an index", [adrp, 0xf861_6801]),
        ]
        for (name, words) in rows {
            let all = lines(memory(LineRig.arm(words)))
            XCTAssertEqual(all.filter { $0.hint?.kind == .value }.count, 0, name)
        }
        // Who jumps to the first one passes both.
        XCTAssertEqual(hints([adrp, nop, 0x9100_4000, 0x17ff_fffd])[2], "0x100001010: 0")
    }

    func testAPairOverTheTopOfThePage() {
        let all = lines(memory(LineRig.arm([adrp, nop, nop, 0x9100_4000])), from: start + 12)
        XCTAssertEqual(all.first?.hint?.text, "0x100001010: 0")
        XCTAssertEqual(all.first?.address, start + 12)
    }

    // MARK: Targets

    func testANameBehindAJumpAlsoThroughATable() {
        let names = LineNames(names: [start: "main", data + 0x80: "_puts"])
        let slot = LineRig.number(data + 0x80)
        // bl +8, ret, then the table jump: adrp x16; ldr x16, [x16, #8]; br x16
        let plain = lines(memory(LineRig.arm([0x9400_0002, 0xd65f_03c0, 0xb000_0010, 0xf940_0610, 0xd61f_0200]), [UInt8](repeating: 0, count: 8) + slot), names)
        XCTAssertEqual(plain.first?.hint?.text, "_puts")
        XCTAssertEqual(plain.first?.hint?.parts.map(\.meaning), [.name])
        XCTAssertEqual(plain.first?.target, start + 8, "the jump itself goes to the table")
        XCTAssertEqual(plain.first?.hint?.address, data + 0x80)
        // With signatures: adrp x17; add x17, x17, #8; ldr x16, [x17]; braa x16, x17
        let signed = lines(memory(LineRig.arm([0x9400_0002, 0xd65f_03c0, 0xb000_0011, 0x9100_2231, 0xf940_0230, 0xd71f_0a11]),
                                  [UInt8](repeating: 0, count: 8) + LineRig.number(data + 0x80 | 0x8123 << 48), .arm64e), names)
        XCTAssertEqual(signed.first?.hint?.text, "_puts")
        // br goes elsewhere than what was fetched: no table jump.
        let other = lines(memory(LineRig.arm([0x9400_0002, 0xd65f_03c0, 0xb000_0010, 0xf940_0610, 0xd61f_0220]), [UInt8](repeating: 0, count: 8) + slot), names)
        XCTAssertEqual(other.first?.hint?.text, "main + 0x8")
        // call +1 over a ret to jmp [rip + x]; and call [rip + x] itself
        let table = lines(memory(intel("e8 01 00 00 00 c3 ff 25 f4 0f 00 00"), slot, .x86_64), names)
        XCTAssertEqual(table.prefix(3).map { $0.hint?.text }, ["_puts", nil, "_puts"])
        XCTAssertEqual(lines(memory(intel("ff 15 fa 0f 00 00"), slot, .x86_64), names).first?.hint?.text, "_puts")
        XCTAssertEqual(lines(memory(intel("ff 15 fa 0f 00 00"), slot, .x86_64)).first?.hint?.text, "0x100001080")
    }

    func testATableThatIsStillLoading() {
        let own = memory(LineRig.arm([0x9400_0002, 0xd65f_03c0, 0xb000_0010, 0xf940_0610, 0xd61f_0200]))
        own.late = [data...data + 255]
        var pages = CodePages()
        let page = pages.page(from: start, count: 5, memory: own, names: LineNames(names: [start: "main"]))
        XCTAssertEqual(page.lines.count, 5)
        XCTAssertTrue(page.isWaiting)
        XCTAssertEqual(page.lines.first?.hint?.text, "main + 0x8")
    }

    // MARK: Values and constants

    func testTheTypeComesFromTheInstruction() {
        let ones = [UInt8](repeating: 0xff, count: 8)
        let rows: [(UInt32, [UInt8], String)] = [
            (0x39c0_0001, ones, "-1"), (0x3940_0001, ones, "255 (0xff, -1)"), (0x7940_0001, [1, 2], "513 (0x201)"),
            (0x79c0_0001, ones, "-1"), (0xb980_0001, ones, "-1"), (0xbd40_0000, [0, 0, 0xc0, 0x3f], "1.5"),
            (0xfd40_0000, [0, 0, 0, 0, 0, 0, 4, 0x40], "2.5"), (0x3dc0_0000, [1], "01" + String(repeating: " 00", count: 15)),
        ]
        for (word, bytes, wanted) in rows { XCTAssertEqual(hints([adrp, word], bytes).last, "0x100001000: " + wanted, wanted) }
        let own: [(String, [UInt8], String)] = [
            ("48 8b 05 f9 0f 00 00", [9], "9"), ("0f b6 05 f9 0f 00 00", [200], "200 (0xc8, -56)"), ("0f be 05 f9 0f 00 00", [200], "-56"),
            ("f3 0f 10 05 f8 0f 00 00", [0, 0, 0xc0, 0x3f], "1.5"), ("f2 0f 10 05 f8 0f 00 00", [0, 0, 0, 0, 0, 0, 4, 0x40], "2.5"),
            ("f3 0f 2a 05 f8 0f 00 00", ones, "-1"), ("48 8d 05 f9 0f 00 00", Array("text".utf8), "\"text\""),
        ]
        for (code, bytes, wanted) in own {
            XCTAssertEqual(lines(memory(intel(code), bytes, .x86_64)).first?.hint?.text, "0x100001000: " + wanted, code)
        }
    }

    func testAGuessTakesAPointerThenATextThenANumber() {
        let add: [UInt32] = [adrp, 0x9100_0000]
        let names = LineNames(names: [data + 0x80: "_table"])
        XCTAssertEqual(hints(add, LineRig.number(data + 0x84), names).last, "0x100001000: 0x100001084 → _table + 0x4")
        XCTAssertEqual(hints(add, LineRig.number(data + 0x10) + LineRig.number(0) + Array("there".utf8)).last, "0x100001000: 0x100001010 → \"there\"")
        XCTAssertEqual(hints(add, LineRig.number(start)).last, "0x100001000: 0x100000000")
        XCTAssertEqual(hints(add, Array("Grüße\n".utf8)).last, "0x100001000: \"Grüße\\u{A}\"")
        XCTAssertEqual(hints(add, Array("abc".utf8)).last, "0x100001000: 6513249 (0x636261)", "too short for a text")
        XCTAssertEqual(hints(add, [0xff, 0xfe, 0xfd, 0xfc]).last, "0x100001000: 4244504319 (0xfcfdfeff, -50462977)")
        XCTAssertEqual(hints(add, [], LineNames(names: [data: "_count"])).last, "_count: 0")
        XCTAssertEqual(hints(add, [], LineNames(names: [data: "_run"], functions: [data...data + 9])).last, "_run", "code is no value")
        let long = hints(add, [UInt8](repeating: 65, count: 200)).last ?? nil
        XCTAssertEqual(long, "0x100001000: \"" + String(repeating: "A", count: CodeLimits.textBytes) + "…\"")
    }

    func testAConstantInItsOtherForms() {
        let rows: [(UInt32, String?)] = [
            (0x5280_0540, "42"), (0x5280_0040, nil), (0x9140_0420, "0x1000, 4096"), (0x9280_0000, "0xffffffffffffffff, 18446744073709551615, -1"),
            (0x1280_0000, "0xffffffff, 4294967295, -1"), (0xf101_041f, "65, 'A'"), (LineRig.nop, nil), (0xf940_0c20, nil),
        ]
        for (word, wanted) in rows {
            let hint = lines(memory(LineRig.arm([word]))).first?.hint
            // What is written in the line already is not said again.
            XCTAssertEqual(hint?.text.replacingOccurrences(of: "#", with: ""), wanted.map { wanted in
                let own = (try? InstructionReaderTests.one(InstructionReaderTests.arm(word)))?.words.last.map { String($0.dropFirst()) } ?? ""
                return wanted.components(separatedBy: ", ").filter { $0 != own }.joined(separator: ", ")
            }, String(word, radix: 16))
        }
        XCTAssertEqual(lines(memory(intel("b8 68 65 6c 6c"), [], .x86_64)).first?.hint?.text, "1819043176, 'hell'")
        XCTAssertEqual(lines(memory(intel("48 8b 43 20"), [], .x86_64)).first?.hint?.text, nil, "a distance is no constant")
    }

    func testAPlaceByTheRegistersOfNow() {
        let stop = CodeStop(at: start, registers: ["x1": data, "x2": .max, "rbx": data])
        // ldr x0, [x1, w2, sxtw #3] and ldr x0, [x1], #8
        XCTAssertEqual(hints([0xf862_d820], [5], nil, stop).last, "0x100000ff8", "below the data")
        XCTAssertEqual(hints([0xf840_8420], [5], nil, stop).last, "0x100001000: 5")
        XCTAssertEqual(hints([0xf940_0060], [5], nil, stop), [nil], "x3 is not known")
        XCTAssertEqual(lines(memory(intel("8b 43 08"), LineRig.number(0) + [6], .x86_64), nil, stop).first?.hint?.text, "0x100001008: 6")
        XCTAssertEqual(lines(memory(intel("64 8b 43 08"), LineRig.number(0) + [6], .x86_64), nil, stop).first?.hint?.text, nil, "fs lies elsewhere")
        let jump = lines(memory(LineRig.arm([0xd61f_0020, 0xd61f_0020])), nil, stop)
        XCTAssertEqual(jump.map(\.target).prefix(2), [data, nil], "only where the program stands")
        XCTAssertEqual(jump.first?.hint?.text, "0x100001000")
    }

    func testNastyNamesAndTextsStaySafeAndShort() {
        let names = ["", "a\u{202E}b\n", String(repeating: "x", count: 100_000), "e" + String(repeating: "\u{301}", count: 50_000), "_Z" + String(repeating: "S_", count: 900)]
        for name in names {
            let hint = lines(memory(LineRig.arm([0x9400_0002])), LineNames(names: [start: name])).first?.hint
            let text = hint?.text ?? "none"
            XCTAssertLessThanOrEqual(text.unicodeScalars.count, CodeLimits.hint)
            XCTAssertFalse(text.unicodeScalars.contains { $0.properties.generalCategory == .format || $0.properties.generalCategory == .control })
            XCTAssertTrue(text.hasSuffix(" + 0x8"))
        }
        let text = hints([adrp, 0x9100_0000], Array("ab\u{202E}cd".utf8)).last ?? nil
        XCTAssertEqual(text, "0x100001000: \"ab\\u{202E}cd\"")
        let all = hints([adrp, 0x9100_0000], LineRig.number(data + 0x80), LineNames(names: [data: names[2], data + 0x80: names[2]])).last ?? nil
        XCTAssertEqual(all?.unicodeScalars.count, CodeLimits.hint)
    }

    // MARK: Will it jump

    func testAllSixteenConditions() throws {
        // For each of the 16 states of N, Z, C and V (N the highest), from the table of the processor's book.
        let table: [(UInt32, UInt16)] = [
            (0, 0xf0f0), (1, 0x0f0f), (2, 0xcccc), (3, 0x3333), (4, 0xff00), (5, 0x00ff), (6, 0xaaaa), (7, 0x5555),
            (8, 0x0c0c), (9, 0xf3f3), (10, 0xaa55), (11, 0x55aa), (12, 0x0a05), (13, 0xf5fa), (14, 0xffff), (15, 0xffff),
        ]
        for (condition, wanted) in table {
            let one = try InstructionReaderTests.one(InstructionReaderTests.arm(0x5400_0040 | condition))
            var found: UInt16 = 0
            for state in 0..<16 where CodeStop(at: 0, registers: ["nzcv": UInt64(state) << 28]).willJump(one) == true { found |= 1 << UInt16(state) }
            XCTAssertEqual(found, wanted, one.mnemonic)
            XCTAssertTrue(CodeStop(at: 0, registers: [:]).willJump(one) == nil, "unknown flags, no answer")
        }
    }

    func testRegistersAndIntelsConditions() throws {
        let arm: [(UInt32, UInt64, Bool)] = [
            (0xb400_0040, 0, true), (0xb400_0040, 1 << 40, false), (0x3400_0040, 1 << 40, true), (0xb500_0040, 1, true), (0xb500_0040, 0, false),
            (0xb7f8_0040, 1 << 63, true), (0xb7f8_0040, 1, false), (0xb6f8_0040, 1 << 63, false), (0xb6f8_0040, 1, true),
        ]
        for (word, value, wanted) in arm {
            let one = try InstructionReaderTests.one(InstructionReaderTests.arm(word))
            XCTAssertEqual(CodeStop(at: 0, registers: ["x0": value]).willJump(one), wanted, one.mnemonic + " \(value)")
            XCTAssertTrue(CodeStop(at: 0, registers: ["x1": value]).willJump(one) == nil)
        }
        let (c, p, z, s, o) = (UInt64(1), UInt64(1 << 2), UInt64(1 << 6), UInt64(1 << 7), UInt64(1 << 11))
        // 0x70 to 0x7f: the flags with which each jumps; its neighbour jumps with the others.
        let intel: [([UInt64], [UInt64])] = [([o], [0, c]), ([c, c | z], [0, z]), ([z], [0, c]), ([c, z], [0, s]), ([s], [0, o]), ([p], [0, c]), ([s, o], [0, s | o]), ([z, s, o], [0, s | o])]
        for (number, (yes, no)) in intel.enumerated() {
            let one = try InstructionReaderTests.one([UInt8(0x70 + number * 2), 5], .x86_64), other = try InstructionReaderTests.one([UInt8(0x71 + number * 2), 5], .x86_64)
            for (flags, wanted) in yes.map({ ($0, true) }) + no.map({ ($0, false) }) {
                let stop = CodeStop(at: 0, registers: ["rflags": flags])
                XCTAssertEqual(stop.willJump(one), wanted, one.mnemonic + " \(flags)")
                XCTAssertEqual(stop.willJump(other), !wanted, other.mnemonic + " \(flags)")
            }
            XCTAssertTrue(CodeStop(at: 0, registers: [:]).willJump(one) == nil)
        }
        for (bytes, count, wanted) in [([0xe3, 5], 0, true), ([0xe3, 5], 1, false), ([0xe2, 5], 1, false), ([0xe2, 5], 0, true)] as [([UInt8], UInt64, Bool)] {
            XCTAssertEqual(CodeStop(at: 0, registers: ["rcx": count]).willJump(try InstructionReaderTests.one(bytes, .x86_64)), wanted)
        }
        let stop = CodeStop(at: start + 4, registers: ["x0": 0])
        XCTAssertEqual(lines(memory(LineRig.arm([0xb400_0040, 0xb400_0040])), nil, stop).prefix(2).map(\.willJump), [nil, true], "only where it stands")
    }
}
