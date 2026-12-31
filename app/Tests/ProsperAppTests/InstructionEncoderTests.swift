import Foundation
import InstructionCore
@testable import InstructionEncoderCore
import XCTest

/// #3413: a typed line of ARM to its bytes. The line lies at 0x100000000 where nothing else is said.
final class InstructionEncoderTests: XCTestCase {
    private static let start = InstructionReaderTests.start

    private func word(_ text: String, at address: UInt64 = start, target: UInt64? = nil) throws -> UInt32 {
        let bytes = try InstructionEncoder.encode(text, at: address, target: target)
        XCTAssertEqual(bytes.count, 4, text)
        return bytes.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// The fault, or nil when there were bytes.
    private func fault(_ text: String, at address: UInt64 = start, target: UInt64? = nil) -> InstructionFault? {
        do throws(InstructionFault) {
            _ = try InstructionEncoder.encode(text, at: address, target: target)
            return nil
        } catch { return error }
    }

    /// `piece` is the last such piece of the text. Empty: the end.
    private func refused(_ text: String, _ reason: InstructionFaultReason, _ piece: String, at address: UInt64 = start, target: UInt64? = nil,
                         line: UInt = #line) {
        let found = (text as NSString).range(of: piece, options: .backwards)
        let place = piece.isEmpty ? text.utf16.count ..< text.utf16.count : found.location ..< found.location + found.length
        XCTAssertEqual(fault(text, at: address, target: target), .init(reason, place), text, line: line)
    }

    private static func whole(_ lowest: Int64, _ highest: UInt64, _ step: UInt64 = 1) -> InstructionFaultReason {
        .constantDoesNotFit(.whole(lowest: lowest, highest: highest, step: step))
    }

    private func read(_ word: UInt32, at address: UInt64 = start) throws -> Instruction {
        try InstructionReaderTests.one(InstructionReaderTests.arm(word), at: address)
    }

    private func text(_ one: Instruction) -> String { one.mnemonic + " " + one.operands }

    // MARK: Known answers

    func testEachFormHasItsKnownBytes() throws {
        XCTAssertEqual(InstructionEncoderAnswers.rows.count, 254)
        for (expected, text) in InstructionEncoderAnswers.rows {
            let got = try? word(text)
            XCTAssertEqual(got, expected, "\(text): \(fault(text).map { "\($0)" } ?? String(got ?? 0, radix: 16))")
        }
    }

    func testWhatIsReadCanBeTypedAgain() throws {
        for (expected, typed) in InstructionEncoderAnswers.rows {
            let printed = text(try read(expected))
            XCTAssertEqual(try? word(printed), expected, "\(typed): \(printed)")
        }
    }

    func testBigLettersAndOddBlanks() throws {
        for (expected, typed) in InstructionEncoderAnswers.rows {
            XCTAssertEqual(try? word(typed.uppercased()), expected, typed.uppercased())
            var wide = typed
            for mark in [",", "[", "]", "#", "!"] { wide = wide.replacingOccurrences(of: mark, with: " \t\(mark)  ") }
            XCTAssertEqual(try? word("  " + wide + " \n"), expected, wide)
            XCTAssertEqual(try? word(typed.replacingOccurrences(of: "#", with: "")), expected, "\(typed) without #")
            XCTAssertEqual(try? word(typed.replacingOccurrences(of: ", ", with: ",")), expected, "\(typed) without blanks")
        }
    }

    func testTheSixteenConditions() throws {
        let names = ["eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"]
        for (number, name) in names.enumerated() {
            let expected = 0x5400_0040 | UInt32(number)
            XCTAssertEqual(try? word("b.\(name) 0x100000008"), expected, name)
            XCTAssertEqual(try? word("b\(name) 0x100000008"), expected, name)
        }
        XCTAssertEqual(try word("b.hs 0x100000008"), 0x5400_0042)
        XCTAssertEqual(try word("blo 0x100000008"), 0x5400_0043)
        refused("b.xx 0x100000008", .notUnderstood, "b.xx")
    }

    func testOtherNamesOfRegistersAndNumbers() throws {
        XCTAssertEqual(try word("ret lr"), 0xd65f_03c0)
        XCTAssertEqual(try word("mov fp, sp"), 0x9100_03fd)
        XCTAssertEqual(try word("mov w0, #0X64"), 0x5280_0c80)
        XCTAssertEqual(try word("fmov s0, 1"), 0x1e2e_1000)
        XCTAssertEqual(try word("fmov s0, #1.25e-1"), 0x1e28_1000)
        XCTAssertEqual(try word("fmov d0, #-1"), 0x1e7e_1000)
        XCTAssertEqual(try word("ldr x0, [x1], #0xfffffffffffffff8"), 0xf85f_8420, "as the reader writes -8 there")
    }

    // MARK: Addresses

    func testATargetHandedOver() throws {
        let to = Self.start + 8
        for (typed, expected) in [("b update_health", 0x1400_0002), ("b", 0x1400_0002), ("bl -[Game hit:by:], x", 0x9400_0002),
                                  ("beq a, b<c>(d) é 😀", 0x5400_0040), ("cbz x0, game+10", 0xb400_0040), ("cbz x0", 0xb400_0040),
                                  ("cbz x0,", 0xb400_0040), ("tbnz w1, #2, there", 0x3710_0041), ("adr x0, text", 0x1000_0040),
                                  ("b 0x100000008", 0x1400_0002)] as [(String, UInt32)] {
            XCTAssertEqual(try? word(typed, target: to), expected, typed)
        }
        XCTAssertEqual(try word("adrp x0, page", target: 0x1_0000_1000), 0xb000_0000)
        refused("b 0x10000000c", .notUnderstood, "0x10000000c", target: to)
        refused("nop", .notUnderstood, "nop", target: to)
        refused("tbz x0", .notUnderstood, "", target: to)
        refused("cbz there", .notUnderstood, "there", target: to)
        refused("b there", .notAligned(to: 4), "there", target: to + 1)
        refused("adrp x0, page", .notAligned(to: 4096), "page", target: to)
        refused("b update_health", .notUnderstood, "update_health")
    }

    func testAddressesGoRoundAtTheEnd() throws {
        XCTAssertEqual(try word("b 4", at: .max - 3), 0x1400_0002)
        XCTAssertEqual(try word("b 0xfffffffffffffffc", at: 4), 0x17ff_fffe)
        XCTAssertEqual(try word("adrp x0, 0", at: .max - 3), 0xb000_0000)
    }

    func testTooFarSaysHowFar() {
        func row(_ text: String, _ distance: Int64, _ lowest: Int64, _ highest: Int64, _ piece: String, line: UInt = #line) {
            refused(text, .tooFar(distance: distance, lowest: lowest, highest: highest), piece, line: line)
        }
        row("b 0x108000000", 0x800_0000, -0x800_0000, 0x7ff_fffc, "0x108000000")
        row("bl 0xf7fffffc", -0x800_0004, -0x800_0000, 0x7ff_fffc, "0xf7fffffc")
        row("b.eq 0x100100000", 0x10_0000, -0x10_0000, 0xf_fffc, "0x100100000")
        row("cbz x0, #0xffeffffc", -0x10_0004, -0x10_0000, 0xf_fffc, "#0xffeffffc")
        row("tbz x0, #1, 0x100008000", 0x8000, -0x8000, 0x7ffc, "0x100008000")
        row("tbnz x0, #1, 0xffff7ffc", -0x8004, -0x8000, 0x7ffc, "0xffff7ffc")
        row("adr x0, 0x100100000", 0x10_0000, -0x10_0000, 0xf_ffff, "0x100100000")
        row("adr x0, 0xffefffff", -0x10_0001, -0x10_0000, 0xf_ffff, "0xffefffff")
        row("adrp x0, 0x200000000", 0x1_0000_0000, -0x1_0000_0000, 0xffff_f000, "0x200000000")
        row("adrp x0, 0xfffffffffffff000", -0x1_0000_1000, -0x1_0000_0000, 0xffff_f000, "0xfffffffffffff000")
    }

    func testNotAligned() {
        refused("b 0x100000002", .notAligned(to: 4), "0x100000002")
        refused("adrp x0, 0x100000008", .notAligned(to: 4096), "0x100000008")
        refused("ldr x0, [x1, #260]", .notAligned(to: 8), "#260")
        refused("ldrh w0, [x1, #257]", .notAligned(to: 2), "#257")
        refused("ldp x0, x1, [x2, #4]", .notAligned(to: 8), "#4")
        refused("stp w0, w1, [x2], #2", .notAligned(to: 4), "#2")
        refused("nop", .notAligned(to: 4), "nop", at: Self.start + 2)
    }

    // MARK: Constants

    func testConstantsThatDoNotFit() {
        for (text, reason, piece) in [
            ("tbz x0, #64, 0x100000008", Self.whole(0, 63), "#64"), ("tbz w0, #32, 0x100000008", Self.whole(0, 31), "#32"),
            ("mov w0, #0x100000000", Self.whole(-0x8000_0000, 0xffff_ffff), "#0x100000000"),
            ("mov w0, #-0x80000001", Self.whole(-0x8000_0000, 0xffff_ffff), "#-0x80000001"),
            ("mov x0, #-0x8000000000000001", Self.whole(.min, .max), "#-0x8000000000000001"),
            ("mov x0, #0x10000000000000000", Self.whole(.min, .max), "#0x10000000000000000"),
            ("movz x0, #0x10000", Self.whole(0, 0xffff), "#0x10000"), ("movk x0, #-1", Self.whole(0, 0xffff), "#-1"),
            ("movk x0, #1, lsl #64", Self.whole(0, 48, 16), "lsl #64"), ("movn w0, #1, lsl #32", Self.whole(0, 16, 16), "lsl #32"),
            ("movz x0, #1, lsl #8", Self.whole(0, 48, 16), "lsl #8"),
            ("add x0, x1, #4097", Self.whole(0, 0xff_f000, 4096), "#4097"), ("cmp x0, #0x1000000", Self.whole(0, 0xff_f000, 4096), "#0x1000000"),
            ("sub x0, x1, #-4097", Self.whole(-0xff_f000, 0, 4096), "#-4097"),
            ("add x0, x1, #4096, lsl #12", Self.whole(0, 4095), "#4096"), ("add x0, x1, #1, lsl #13", Self.whole(0, 12, 12), "lsl #13"),
            ("add x0, x1, x2, lsl #64", Self.whole(0, 63), "lsl #64"), ("cmp w0, w1, asr #32", Self.whole(0, 31), "asr #32"),
            ("eor w0, w1, w2, ror #32", Self.whole(0, 31), "ror #32"), ("tst x0, x1, lsl #-1", Self.whole(0, 63), "#-1"),
            ("ldr x0, [x1, #32768]", Self.whole(0, 32760, 8), "#32768"), ("ldr w0, [x1, #16384]", Self.whole(0, 16380, 4), "#16384"),
            ("strh w0, [x1, #8192]", Self.whole(0, 8190, 2), "#8192"), ("ldrb w0, [x1, #4096]", Self.whole(0, 4095), "#4096"),
            ("ldr x0, [x1, #-257]", Self.whole(-256, 255), "#-257"), ("ldur x0, [x1, #256]", Self.whole(-256, 255), "#256"),
            ("ldr x0, [x1, #256]!", Self.whole(-256, 255), "#256"), ("str x0, [x1], #-257", Self.whole(-256, 255), "#-257"),
            ("ldr x0, [x1, x2, lsl #2]", Self.whole(0, 3, 3), "lsl #2"), ("ldrb w0, [x1, x2, lsl #1]", Self.whole(0, 0), "lsl #1"),
            ("ldp x0, x1, [x2, #512]", Self.whole(-512, 504, 8), "#512"), ("stp x0, x1, [x2, #-520]!", Self.whole(-512, 504, 8), "#-520"),
            ("ldp w0, w1, [x2], #256", Self.whole(-256, 252, 4), "#256"), ("stp s0, s1, [x2, #-260]", Self.whole(-256, 252, 4), "#-260"),
            ("fmov s0, #0", .constantDoesNotFit(.real(below: -0.125, above: 0.125)), "#0"),
            ("fmov d0, #1.1", .constantDoesNotFit(.real(below: 1.0625, above: 1.125)), "#1.1"),
            ("fmov d0, #32.0", .constantDoesNotFit(.real(below: 31, above: 31)), "#32.0"),
            ("fmov d0, #-1e999", .constantDoesNotFit(.real(below: -31, above: -31)), "#-1e999"),
        ] as [(String, InstructionFaultReason, String)] { refused(text, reason, piece) }
    }

    func testAMoveThatNeedsSeveral() {
        refused("mov x0, #0x12345", .needsSeveral, "#0x12345")
        refused("mov w0, #0x12345678", .needsSeveral, "#0x12345678")
        refused("mov x0, #-0x12345", .needsSeveral, "#-0x12345")
    }

    /// Made here by turning runs of ones, not by our own way back from a value to its fields.
    private static let patterns: Set<UInt64> = {
        var all: Set<UInt64> = []
        for size in [2, 4, 8, 16, 32, 64] as [UInt64] {
            for ones in 1 ..< size {
                for turn in 0 ..< size {
                    var value: UInt64 = 0
                    for bit in 0 ..< 64 as Range<UInt64> where (bit + turn) % size < ones { value |= 1 << bit }
                    all.insert(value)
                }
            }
        }
        return all
    }()

    /// The constant as the C reader writes it.
    private func constant(_ one: Instruction) -> UInt64? {
        guard let digits = one.operands.split(separator: "#").last else { return nil }
        let isNegative = digits.hasPrefix("-"), size = digits.drop { $0 == "-" }
        let value = size.hasPrefix("0x") ? UInt64(size.dropFirst(2), radix: 16) : UInt64(size)
        return value.map { isNegative ? 0 &- $0 : $0 }
    }

    func testEachLogicalConstant() throws {
        XCTAssertEqual(Self.patterns.count, 5334)
        var viaPattern = 0
        for value in Self.patterns {
            guard let word = try? word("mov x7, #\(value)") else { return XCTFail("\(value): \(String(describing: fault("mov x7, #\(value)")))") }
            let one = try read(word)
            guard one.mnemonic == "mov", one.operands.hasPrefix("x7, "), constant(one) == value else { return XCTFail("\(value): \(text(one))") }
            if word >> 23 == 0b1_0110_0100 { viaPattern += 1 }
            let field = ArmConstant.pattern(value, isWide: true)
            XCTAssertNotNil(field)
            // The same pattern in the instruction that takes any of them.
            let direct = try read(0xb200_03e0 | (field ?? 0) << 10)
            guard direct.kind == .other, constant(direct) == value else { return XCTFail("\(value): \(text(direct))") }
        }
        XCTAssertGreaterThan(viaPattern, 4000)
        XCTAssertNil(ArmConstant.pattern(0, isWide: true))
        XCTAssertNil(ArmConstant.pattern(.max, isWide: true))
        XCTAssertNil(ArmConstant.pattern(0xffff_ffff, isWide: false))
    }

    func testOtherConstantsAreRefused() {
        var dice = EncoderDice(state: 3413), refusedOnes = 0
        for _ in 0 ..< 4000 {
            // Two quarters at random between zeros or ones: near what fits.
            let value = dice.next() % 2 == 0 ? dice.next() : (dice.next() & 0xffff_ffff) << (dice.next() % 33) ^ (dice.next() % 2 == 0 ? 0 : .max)
            let quarters = (0 ..< 4).map { value >> ($0 * 16) & 0xffff }
            let isMove = quarters.filter { $0 != 0 }.count <= 1 || quarters.filter { $0 != 0xffff }.count <= 1
            let expected = !isMove && !Self.patterns.contains(value)
            let reason = fault("mov x0, #\(value)")?.reason
            guard reason == (expected ? .needsSeveral : nil) else { return XCTFail("\(value): \(String(describing: reason))") }
            XCTAssertEqual(ArmConstant.pattern(value, isWide: true) != nil, Self.patterns.contains(value), "\(value)")
            if expected { refusedOnes += 1 }
        }
        XCTAssertGreaterThan(refusedOnes, 2000)
    }

    // MARK: Refusals

    func testRegistersThatAreNotPossible() {
        for (text, piece) in [
            ("ret w0", "w0"), ("br sp", "sp"), ("blr w8", "w8"), ("cbz sp, 0x100000008", "sp"), ("cbz s0, 0x100000008", "s0"),
            ("adr w0, 0x100000008", "w0"), ("mov x0, w1", "w1"), ("mov sp, xzr", "xzr"), ("mov xzr, sp", "xzr"), ("mov x31, #1", "x31"),
            ("movz sp, #1", "sp"), ("add xzr, x0, #1", "xzr"), ("adds sp, x0, #1", "sp"), ("cmp xzr, #1", "xzr"), ("add x0, w1, #1", "w1"),
            ("add x0, x1, w2", "w2"), ("add s0, s1, s2", "s0"), ("and sp, x0, x1", "sp"), ("tst x0, w1", "w1"), ("mul x0, x1, w2", "w2"),
            ("ldr sp, [x0]", "sp"), ("ldr x0, [w1]", "w1"), ("ldr x0, [xzr]", "xzr"), ("ldrb x0, [x1]", "x0"), ("ldrsw w0, [x1]", "w0"),
            ("ldrh s0, [x1]", "s0"), ("ldr x0, [x1, w2]", "w2"), ("ldr x0, [x1, x2, uxtw]", "x2"), ("ldr x0, [x1, w2, lsl #3]", "w2"),
            ("ldr x0, [x1, sp]", "sp"), ("ldr x1, [x1, #8]!", "x1"), ("str w1, [x1], #8", "w1"), ("ldp x0, x0, [x1]", "x0"),
            ("ldp x0, w1, [x2]", "w1"), ("stp x0, x1, [x1, #16]!", "x1"), ("fmov s0, d1", "d1"), ("fmov x0, s0", "s0"), ("fmov x0, #1.0", "x0"),
            ("fmov x0, x1", "x1"), ("fadd s0, d1, s2", "d1"), ("fmul x0, x1, x2", "x0"),
        ] {
            let got = fault(text)
            XCTAssertEqual(got?.reason, .registerNotPossible, text)
            guard let place = got?.place else { continue }
            XCTAssertEqual((text as NSString).substring(with: NSRange(place)), piece, text)
        }
        XCTAssertEqual(fault("ldr x1, [x1, #8]!")?.place, 4 ..< 6, "the one that is loaded, not the one in the brackets")
        XCTAssertEqual(fault("ldp x0, x0, [x1]")?.place, 8 ..< 10)
    }

    func testWhatIsNotOffered() {
        for (text, piece) in [
            ("brk #0", "brk"), ("svc 0x80", "svc"), ("madd x0, x1, x2, x3", "madd"), ("ldrsb w0, [x1]", "ldrsb"), ("csel x0, x1, x2, eq", "csel"),
            ("and x0, x1, #1", "#1"), ("tst w0, #0xff", "#0xff"), ("ldr x0, 0x100000008", "0x100000008"), ("add x0, sp, x1", "sp"),
            ("cmp sp, x1", "sp"), ("add x0, x1, w2, uxtw", "uxtw"), ("mov sp, #1", "sp"), ("mov s0, s1", "s0"), ("mov x0, d1", "d1"),
            ("ldr q0, [x1]", "q0"), ("fadd v0.4s, v1.4s, v2.4s", "v0.4s"), ("ldur x0, [x1], #8", "[x1]"), ("ldur x0, [x1, x2]", "[x1, x2]"),
        ] {
            let got = fault(text)
            XCTAssertEqual(got?.reason, .notOffered, text)
            guard let place = got?.place else { continue }
            XCTAssertEqual((text as NSString).substring(with: NSRange(place)), piece, text)
        }
    }

    func testWhatIsNotUnderstood() {
        for (text, piece) in [
            ("", ""), ("   ", ""), ("hello", "hello"), ("é", "é"), ("😀 nop", "😀"), ("nop x0", "x0"), ("nop,", ","), ("0x1f2003d5", "0x1f2003d5"),
            ("mov", ""), ("mov x0", ""), ("mov x0,", ""), ("mov x0 #1", "#"), ("mov x0, #", ""), ("mov x0, #one", "one"), ("mov x0, #1x", "1x"),
            ("mov x0, #0x", "0x"), ("mov x0, #1.5", "#1.5"), ("mov x0, #1, lsl #16", "lsl #16"), ("mov x01, #1", "x01"), ("mov x0, --1", "-"),
            ("add x0, #1", ""), ("add x0, x1", ""), ("add x0, x1, x2, x3", "x3"), ("add x0, x1, x2, ror #1", "ror #1"), ("add x0, x1, x2, lsl", ""),
            ("ldr x0, [x1", ""), ("ldr x0, x1", "x1"), ("ldr x0, [x1]!", "!"), ("ldr x0, [x1, #8]!, #8", "#8"), ("ldr x0, [x1, #8], #8", "#8"),
            ("ldr x0, [x1, x2]!", "!"), ("ldr x0, [x1, x2], #8", "#8"), ("ldr x0, [x1, x2, asr #3]", "asr #3"), ("ldp x0, x1", ""),
            ("ldp x0, x1, [x2, x3]", "[x2, x3]"), ("fmov s0, #0x1.8p1", "0x1.8p1"), ("fmov s0, #1.2.3", "1.2.3"), ("fmov s0, nan", "nan"),
            ("b -8", "-8"), ("b", ""), ("ret; nop", ";"), ("mov x0, x1 // copy", "/"),
        ] {
            let got = fault(text)
            XCTAssertEqual(got?.reason, .notUnderstood, text)
            guard let place = got?.place else { continue }
            let said = (text as NSString).substring(with: NSRange(place))
            XCTAssertEqual(said, piece, text)
        }
    }

    // MARK: The check

    /// Each bit of the word turned round: another instruction, or none, and never let through as what was typed.
    func testBytesThatSaySomethingElseAreFound() throws {
        for typed in ["add x3, x4, #16", "sub x3, x4, x5, lsl #2", "mov x3, #0x1234", "ldr x3, [x4, #16]", "ldrh w3, [x4, w5, sxtw #1]", "ldp x3, x5, [x4], #16",
                      "b.eq 0x100000008", "tbz w3, #3, 0x100000008", "bl 0x100000008", "adrp x3, 0x100001000", "fmov d3, #1.0", "fadd s3, s4, s5", "ret"] {
            let made = try ArmOrderMaker.make(typed, target: nil, at: Self.start)
            let right = try word(typed)
            XCTAssertTrue(InstructionEncoder.readsBack(InstructionReaderTests.arm(right), as: made, at: Self.start), typed)
            for bit in 0 ..< 32 as Range<UInt32> {
                let wrong = right ^ (1 << bit)
                XCTAssertFalse(InstructionEncoder.readsBack(InstructionReaderTests.arm(wrong), as: made, at: Self.start), "\(typed), bit \(bit)")
            }
            for bytes in [[], [0, 0, 0, 0], InstructionReaderTests.arm(right, right)] as [[UInt8]] {
                XCTAssertFalse(InstructionEncoder.readsBack(bytes, as: made, at: Self.start), typed)
            }
        }
    }

    /// One order under two names: the name counts too.
    func testTheNameIsPartOfTheCheck() throws {
        var made = try ArmOrderMaker.make("cmp x0, #1", target: nil, at: Self.start)
        let bytes = InstructionReaderTests.arm(0xf100_041f)
        XCTAssertTrue(InstructionEncoder.readsBack(bytes, as: made, at: Self.start))
        made.names = ["cmn"]
        XCTAssertFalse(InstructionEncoder.readsBack(bytes, as: made, at: Self.start))
    }

    // MARK: Anything

    /// Words near the known ones, read, typed as printed and read again.
    func testWhateverIsReadIsRefusedOrMeansTheSame() throws {
        /// `orr x3, xzr, x4, lsr #0` reads the zero register, `mov x3, x4` does not name it.
        func real(_ names: [String]) -> Set<String> { Set(names).subtracting(["xzr", "wzr"]) }
        var dice = EncoderDice(state: 34130), taken = 0
        for round in 0 ..< 20_000 {
            var bits = InstructionEncoderAnswers.rows[Int(dice.next() % UInt64(InstructionEncoderAnswers.rows.count))].0
            for _ in 0 ..< 1 + dice.next() % 6 { bits ^= 1 << UInt32(dice.next() % 32) }
            let old = try read(bits)
            guard old.kind != .unreadable, let again = try? word(text(old)) else { continue }
            taken += 1
            let new = try read(again)
            // A shift by nothing is not written again.
            guard text(new) == text(old) || old.operands.replacingOccurrences(of: "#0x", with: "").contains("#0"), new.kind == old.kind, new.target == old.target, new.dataAddress == old.dataAddress,
                  new.memory == old.memory, real(new.registersRead) == real(old.registersRead), real(new.registersWritten) == real(old.registersWritten)
            else { return XCTFail("round \(round): \(text(old)) came back as \(text(new))") }
        }
        XCTAssertGreaterThan(taken, 3000)
    }

    func testAnyTextIsAnsweredWithoutATrap() {
        let pieces = ["mov", "add", "ldr", "ldp", "stp", "b", "b.eq", "tbz", "adrp", "fmov", "cmp", "ret", "movk", "ldur", "x0", "x1", "w2", "sp", "xzr", "wzr",
                      "s0", "d31", "x31", "q0", "#", "-", "0", "1", "8", "4095", "0xffff", "0xffffffffffffffff", "99999999999999999999", "1.5", "1e", "1e9", ".",
                      "0x", ",", ",", ",", "[", "]", "!", "lsl", "ror", "sxtw", " ", " ", "\t", "\n", "é", "😀", "\u{0}", "+", "_"]
        var dice = EncoderDice(state: 341), bytes = 0
        for _ in 0 ..< 30_000 {
            let text = (0 ..< dice.next() % 12).map { _ in pieces[Int(dice.next() % UInt64(pieces.count))] + (dice.next() % 3 == 0 ? "" : " ") }.joined()
            let target = dice.next() % 4 == 0 ? dice.next() : nil, address = dice.next() % 2 == 0 ? dice.next() & ~3 : Self.start
            guard let fault = fault(text, at: address, target: target) else {
                bytes += 1
                continue
            }
            guard fault.place.lowerBound >= 0, fault.place.upperBound <= text.utf16.count, fault.reason != .readsBackDifferently else {
                return XCTFail("\(text.debugDescription) at \(address), \(String(describing: target)): \(fault)")
            }
        }
        XCTAssertGreaterThan(bytes, 20)
    }
}

struct EncoderDice {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
