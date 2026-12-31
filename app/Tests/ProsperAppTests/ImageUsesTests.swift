import Foundation
@testable import ImageUsesCore
import InstructionCore
@testable import ProcessMemoryCore
import XCTest

/// #3414: who uses a text, a function or an address of a library.
final class ImageUsesTests: XCTestCase {
    private typealias A = ArmWord
    private typealias M = ImageUsesMaker
    private typealias R = ImageUsesRig
    private let base = ImageUsesMaker.base

    private func arm(_ words: [UInt32], starts: [UInt64] = [0x1000]) throws -> [String] {
        R.lines(try R.read(M(sections: [.init(name: "__text", at: 0x1000, bytes: M.words(words), flags: M.code)], starts: starts)))
    }

    // MARK: ARM

    func testEachKindOnArm() throws {
        let code: [UInt32] = [
            A.bl(0x1000, 0x1040), A.b(0x1004, 0x1008), A.bEqual(0x1008, 0x1010), A.cbz(3, 0x100C, 0x1000), A.tbnz(4, 0x1010, 0x1014),
            A.adr(1, 0x1014, 0x1033), A.adrp(8, 0x1018, 0x4128), A.add(0, 8, 0x4128), A.adrp(9, 0x1020, 0x4200), A.ldr(9, 9, 0x4208),
            A.adrp(10, 0x1028, 0x4200), A.str(1, 10, 0x4210), A.ldrBeside(2, 0x1030, 0x1038), A.ret, 7, 0,
            A.b(0x1040, 0x1000), A.nop,
        ]
        XCTAssertEqual(try arm(code, starts: [0x1000, 0x1040]), [
            "1000 1040 call", "1004 1008 jump", "1008 1010 conditionalJump", "100c 1000 conditionalJump", "1010 1014 conditionalJump",
            "1014 1033 data", "101c 4128 data", "1024 4208 data", "102c 4210 data", "1030 1038 data", "1040 1000 jump",
        ])
        // Out of the library, or a call into its data: that is no code.
        XCTAssertEqual(try arm([A.bl(0x1000, 0x40_0000), A.bl(0x1004, 0x4000), A.adr(1, 0x1008, 0x9_0000)]), [])
    }

    /// An ADRP names a page only; the word with the rest may stand further on, or be of something else.
    func testWhichWordsBelongToAPage() throws {
        let page = A.adrp(8, 0x1000, 0x4000), use = A.add(0, 8, 0x10)
        func check(_ words: [UInt32], _ wanted: [String], _ why: String, starts: [UInt64] = [0x1000], line: UInt = #line) throws {
            XCTAssertEqual(try arm(words, starts: starts).filter { $0.hasSuffix("data") }, wanted.map { $0 + " data" }, why, line: line)
        }
        try check([page, A.nop, A.nop, use], ["100c 4010"], "words between")
        try check([page, use, A.ldr(1, 8, 0x20)], ["1004 4010", "1008 4020"], "the page stays when another register is written")
        try check([page, A.add(8, 8, 0x10), A.ldr(1, 8, 0x20)], ["1004 4010"], "its own register is written")
        try check([page, 0xAA01_03E8, use], [], "mov x8, x1")
        try check([page, 0xF840_8508, use], [], "ldr x8, [x8], #8")
        try check([page, 0xA940_2027, use], [], "ldp x7, x8, [x1]")
        try check([page, 0x5280_0028, use], [], "mov w8, #1")
        try check([page, 0xF900_0028, use], ["1008 4010"], "str x8, [x1] writes no register")
        try check([page, 0xFA40_0828, use], ["1008 4010"], "ccmp has flags in the place of a register")
        try check([page, A.bl(0x1004, 0x1000), use], [], "a call may write x8")
        try check([A.adrp(19, 0x1000, 0x4000), A.bl(0x1004, 0x1000), A.add(0, 19, 0x10)], ["1008 4010"], "a call gives x19 back")
        try check([page, 0xD63F_0020, use], [], "blr x1")
        try check([page, 0xD400_0001, use], [], "svc")
        try check([page, use, A.cbz(1, 0x1008, 0x1004)], [], "somebody jumps to the use")
        try check([page, A.cbz(1, 0x1004, 0x100C), use, A.nop], ["1008 4010"], "a jump over it")
        try check([page, A.b(0x1004, 0x1000), use], [], "behind a jump")
        try check([page, A.ret, use], [], "behind the end")
        try check([page, use], [], "the next function", starts: [0x1000, 0x1004])
        try check([page, 0x9140_4100], [], "add x0, x8, #16, lsl #12")
        try check([page, 0x3DC0_0500], ["1004 4010"], "ldr q0, [x8, #16]")
        try check([page, 0x3940_0500], ["1004 4001"], "ldrb w0, [x8, #1]")
        try check([page, 0xF980_0500], ["1004 4008"], "prfm")
        try check([page, A.adrp(8, 0x1004, 0x5000), use], ["1008 5010"], "the later one counts")
    }

    /// Against the C reader's tables: what it says is written must be among what we forget.
    func testNoWrittenRegisterIsMissed() throws {
        var random = PointerMapSeed(state: 3_414), missed: [String] = [], known = 0
        for _ in 0..<40 {
            let words = (0..<500).map { _ in UInt32.random(in: 0...(.max), using: &random) }
            for one in try InstructionReader.read(M.words(words), at: 0x1000, as: .arm64e) where one.kind == .other {
                let word = one.bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                guard word >> 24 != 0xD4, word >> 24 & 0x1F != 0x10 else { continue }
                // `st1 {v0.b}[0], [x5], x28`: the table calls the step x28 written; the processor writes x5 alone.
                let step = word & 0xBF80_0000 == 0x0D80_0000 ? "x\(word >> 16 & 31)" : ""
                known += 1
                let ours = ImageUsesArm.written(word)
                for name in one.registersWritten where name != step && (name.hasPrefix("x") || name.hasPrefix("w")) {
                    guard let number = UInt32(name.dropFirst()), number < 31, ours >> number & 1 == 0 else { continue }
                    missed.append("\(String(word, radix: 16)) \(one.mnemonic) \(one.operands): \(name)")
                }
            }
        }
        XCTAssertGreaterThan(known, 4_000)
        XCTAssertEqual(missed.prefix(30), [])
    }

    func testDataAmongTheCodeIsNoCode() throws {
        let words = [A.nop, A.bl(0x1004, 0x1000), A.bl(0x1008, 0x1000), A.bl(0x100C, 0x1000)]
        var maker = M(sections: [.init(name: "__text", at: 0x1000, bytes: M.words(words), flags: M.code)], starts: [0x1000])
        maker.dataInCode = [(0x1008, 4)]
        XCTAssertEqual(R.lines(try R.read(maker)), ["1004 1000 call", "100c 1000 call"])
    }

    // MARK: Intel

    private func intel(_ bytes: [UInt8], starts: [UInt64]) throws -> ImageUses {
        try R.read(M(cpu: ImageMaker.intel, subtype: 3, sections: [.init(name: "__text", at: 0x1000, bytes: bytes, flags: M.code)], starts: starts))
    }

    func testEachKindOnIntel() throws {
        func near(_ from: UInt64, _ long: UInt64, _ to: UInt64) -> [UInt8] { M.bytes(UInt32(truncatingIfNeeded: to &- from &- long)) }
        var code: [UInt8] = [0xE8] + near(0x1000, 5, 0x1040)                    // call
        code += [0xE9] + near(0x1005, 5, 0x1000)                                // jmp
        code += [0x74, 0xF4]                                                    // je 0x1000
        code += [0x48, 0x8D, 0x05] + near(0x100C, 7, 0x4123)                    // lea rax, [rip + ...]
        code += [0xFF, 0x15] + near(0x1013, 6, 0x4200)                          // call [rip + ...]
        code += [0x06] + [0xE8] + near(0x101A, 5, 0x1000)                       // no instruction; what follows is not trusted
        code += [UInt8](repeating: 0x90, count: 0x40 - code.count) + [0xE8] + near(0x1040, 5, 0x1000)
        XCTAssertEqual(R.lines(try intel(code, starts: [0x1000, 0x1040])), [
            "1000 1040 call", "1005 1000 jump", "100a 1000 conditionalJump", "100c 4123 data", "1013 4200 data", "1040 1000 call",
        ])
    }

    /// The instruction reader takes 65,536 bytes at once; a call lies over that border.
    func testALongFunctionOnIntel() throws {
        let edge = InstructionReader.mostBytes - 2
        let code = [UInt8](repeating: 0x90, count: edge) + [0xE8, 0, 0, 0, 0, 0xE8, 0, 0, 0, 0], start: UInt64 = 0x7000
        var found: [String] = []
        try ImageUsesIntel.read(code[...], at: start, stop: { false }) { found.append("\($0 - start) \($1 - start) \($2)") }
        XCTAssertEqual(found, ["\(edge) \(edge + 5) call", "\(edge + 5) \(edge + 10) call"])
    }

    // MARK: Pointers

    func testWhatAWordOfAChainMeans() {
        func check(_ word: UInt64, _ form: UInt16, _ meaning: ImageUsesChains.Meaning, _ next: UInt64, line: UInt = #line) {
            let found = ImageUsesChains.meaning(word, form: form, base: 0x1000)
            XCTAssertTrue(found.meaning == meaning && found.next == next, "\(found)", line: line)
        }
        let step: UInt64 = 3 << 51, signed: UInt64 = 1 << 63, imported: UInt64 = 1 << 62, high: UInt64 = 0x80 << 43
        check(0x42_0000 | step | high, 1, .pointer(0x42_0000), 24)
        check(0x42_0000 | step | high, 9, .pointer(0x42_1000), 24)
        check(0x42_0000 | step, 12, .pointer(0x42_1000), 24)
        check(0x42_0000 | 0xABCD << 32 | signed, 1, .pointer(0x42_1000), 0)
        check(0x1_0005 | imported | step, 9, .imported(5), 24)
        check(0x1_0005 | imported | signed, 12, .imported(0x1_0005), 0)
        check(0x42_0000 | step | 0x80 << 36, 2, .pointer(0x42_0000), 12)
        check(0x42_0000 | step, 6, .pointer(0x42_1000), 12)
        check(0x1_0005 | 7 << 24 | signed, 6, .imported(0x1_0005), 0)
    }

    /// A chain over a text, a number that only looks like a pointer, a function and an import.
    private func chained(_ chains: [UInt8]?) -> ImageUsesMaker {
        // How far the next one is, in steps of 4 bytes, stands from bit 51 on.
        var maker = M(sections: [
            .init(name: "__text", at: 0x1000, bytes: M.words([A.adrp(8, 0x1000, 0x4010), A.ldr(8, 8, 0x4010), A.ret, A.nop]), flags: M.code),
            .init(name: "__cstring", at: 0x2000, bytes: Array("first\0second".utf8), flags: M.texts),
            .init(name: "__data", at: 0x4000, bytes: [0x2006 | UInt64(4) << 51, base + 0x2000, 1 << 63 | UInt64(2) << 51, 0x1008].flatMap { M.bytes($0) }),
        ], starts: [0x1000, 0x1008])
        maker.chains = chains
        return maker
    }

    func testTheChainsOfAFile() throws {
        let uses = try R.read(chained(M.chains(form: 6, first: 0, imports: ["_open"])))
        XCTAssertEqual(uses.gaps, [])
        XCTAssertEqual(R.lines(uses), ["1004 4010 data", "4000 2006 pointer", "4018 1008 pointer"])
        XCTAssertEqual(uses.importedName(at: base + 0x4010), "_open")
        XCTAssertNil(uses.importedName(at: base + 0x4000))
        XCTAssertEqual(uses.hint(of: base + 0x1000..<base + 0x1008), .imported("_open"))
    }

    func testChainsThatCannotBeRead() throws {
        func gaps(_ chains: [UInt8]) throws -> ImageUsesGaps { try R.read(chained(chains)).gaps }
        let right = M.chains(form: 6, first: 0, imports: ["_open"])
        XCTAssertEqual(try gaps(M.chains(form: 7, first: 0)), .pointerForm)
        XCTAssertEqual(try gaps(M.chains(form: 6, first: 0x3FFC)), .pointers, "out of the page")
        XCTAssertEqual(try gaps(M.chains(form: 6, first: 0, page: 0x2000)), .pointers)
        XCTAssertEqual(try gaps(M.chains(form: 6, first: 0xFFFF)), [], "a page without any")
        for count in 0..<right.count - 7 { XCTAssertEqual(try gaps(Array(right.prefix(count))).isDisjoint(with: [.pointers, .pointerForm]), false, "\(count)") }
        for at in stride(from: 0, to: right.count - 3, by: 4) {
            var bytes = right
            bytes.replaceSubrange(at..<at + 4, with: [255, 255, 255, 255])
            _ = try gaps(bytes)
        }
    }

    /// Without a list the words are pointers; with an old list only where they cannot be mistaken for numbers.
    func testPointersThatStandAsTheyAre() throws {
        var maker = chained(nil)
        XCTAssertEqual(R.lines(try R.read(maker)), ["1004 4010 data", "4008 2000 pointer"])
        maker.hasOldList = true
        XCTAssertEqual(R.lines(try R.read(maker)), ["1004 4010 data", "4008 2000 pointer"])
        maker.base = 0
        let low = try R.read(maker)
        XCTAssertEqual(low.gaps, .pointerForm)
        XCTAssertEqual(R.lines(low, base: 0), ["1004 4010 data"])
    }

    /// Selector, constant string, import: from a text to the code that uses it, through what stands between.
    private func library(slide: UInt64 = 0, sign: UInt64 = 0) -> ImageUsesMaker {
        func pointer(_ offset: UInt64) -> [UInt8] { M.bytes((base + slide + offset) | sign) }
        var maker = M(sections: [
            .init(name: "__text", at: 0x1000, bytes: M.words([
                A.adrp(1, 0x1000, 0x4100), A.ldr(1, 1, 0x4100), A.bl(0x1008, 0x1100), A.ret,        // a selector, then an import
                A.adrp(0, 0x1010, 0x4200), A.add(0, 0, 0x4200), A.b(0x1018, 0x1000), A.nop,         // a constant string
                A.bl(0x1020, 0x110C), A.bl(0x1024, 0x1020), A.ret, A.nop,                           // an import first, and itself
            ]), flags: M.code),
            .init(name: "__stubs", at: 0x1100, bytes: M.words([
                A.adrp(16, 0x1100, 0x4000), A.ldr(16, 16, 0x4000), 0xD61F_0200, A.adrp(16, 0x110C, 0x4008), A.ldr(16, 16, 0x4008), 0xD61F_0200,
            ]), flags: M.stubs, step: 12),
            .init(name: "__objc_methname", at: 0x2000, bytes: Array("jumpHigh:\0".utf8), flags: M.texts),
            .init(name: "__cstring", at: 0x2100, bytes: Array("save.dat\0".utf8), flags: M.texts),
            .init(name: "__got", at: 0x4000, bytes: [UInt8](repeating: 0, count: 16), flags: 6),
            .init(name: "__objc_selrefs", at: 0x4100, bytes: pointer(0x2000), flags: 5),
            .init(name: "__cfstring", at: 0x4200, bytes: M.bytes(UInt64(0)) + M.bytes(UInt64(0x7C8)) + pointer(0x2100) + M.bytes(UInt64(8))),
        ], starts: [0x1000, 0x1010, 0x1020])
        maker.stubNames = ["_open", "_close"]
        return maker
    }

    func testFromATextToTheCodeThatUsesIt() throws {
        let uses = try R.read(library())
        XCTAssertEqual(uses.gaps, [])
        let page = uses.users(of: base + 0x2000..<base + 0x2009)
        XCTAssertEqual(R.lines(page), ["4100 2000 pointer"])
        let holder = try XCTUnwrap(page.rows.first?.holder)
        XCTAssertEqual(holder, base + 0x4100..<base + 0x4108)
        XCTAssertEqual(R.lines(uses.users(of: holder)), ["1004 4100 data"])
        let string = try XCTUnwrap(uses.users(of: base + 0x2100).rows.first?.holder)
        XCTAssertEqual(string, base + 0x4200..<base + 0x4220, "the whole constant string, not the word in it")
        XCTAssertEqual(uses.users(of: string).rows.first?.function, base + 0x1010..<base + 0x1020)
        XCTAssertNil(uses.users(of: base + 0x1000).rows.first?.holder)
        XCTAssertEqual([0x4000, 0x4008, 0x4010].map { uses.importedName(at: base + $0) }, ["_open", "_close", nil])
        XCTAssertEqual(uses.hint(of: base + 0x1000..<base + 0x1010), .text(.init(address: base + 0x2000, length: 9, coding: .ascii)))
        XCTAssertEqual(uses.hint(of: base + 0x1010..<base + 0x1020), .text(.init(address: base + 0x2100, length: 8, coding: .ascii)))
        XCTAssertEqual(uses.hint(of: base + 0x1020..<base + 0x1030), .imported("_close"))
        XCTAssertNil(uses.hint(of: base + 0x1100..<base + 0x1100))
    }

    func testTheSameInMemory() throws {
        let slide: UInt64 = 0x1234_4000, maker = library(slide: slide, sign: 0x5A80_0000_0000_0000)
        let (memory, table) = try R.memory(maker, slide: slide), found = try ImageUses(memory: memory, table: table)
        XCTAssertEqual(R.lines(found, base: base + slide), R.lines(try R.read(library())))
        XCTAssertEqual(found.importedName(at: base + slide + 0x4008), "_close")
        XCTAssertEqual(found.gaps, [])
        // Read of the file and kept, it answers for the running program.
        let kept = try ImageUses(kept: R.read(library()).kept(), for: table.head)
        XCTAssertEqual(kept.users(of: base + slide + 0x4100).rows.map(\.user), [base + slide + 0x1004])
        let text = try XCTUnwrap(kept.text(at: base + slide + 0x2003))
        XCTAssertEqual(ImageUses.shown(text, of: table.head, from: memory, part: nil), "jumpHigh:")
    }

    // MARK: Texts

    private func texts(_ sections: [M.Section], _ settings: ImageUsesSettings = .init()) throws -> [String] {
        let maker = M(sections: sections), (file, table) = try R.table(maker.build())
        let uses = try ImageUses(file: file, part: R.part, table: table, settings: settings)
        return uses.texts().rows.map { "\(R.hex($0.address)) \($0.coding) \(ImageUses.shown($0, of: table.head, from: file, part: R.part) ?? "-")" }
    }

    func testTextsInTheirSections() throws {
        let plain = Array("name\0abc\0\0caf\u{E9} \u{1F600}\0bad\u{1}one\0\u{202E}turned\0".utf8) + [0x61, 0x62, 0x63, 0xC0, 0x80, 0x64, 0] + Array("line\n\0the end".utf8)
        let wide = Array("wide\0h\u{E9}l\u{1F600}\0abc\0last".utf16).flatMap { M.bytes($0) } + M.bytes(UInt16(0xD800))
        let found = try texts([.init(name: "__cstring", at: 0x2000, bytes: plain, flags: M.texts), .init(name: "__ustring", at: 0x3000, bytes: wide)])
        XCTAssertEqual(found, [
            "2000 ascii name", "200a utf8 caf\u{E9} \u{1F600}", "201d utf8 \\u{202E}turned", "202e ascii line\\u{A}", "2034 ascii the end",
            "3000 utf16 wide", "300a utf16 h\u{E9}l\u{1F600}",
        ])
        XCTAssertEqual(try texts([.init(name: "__cstring", at: 0x2000, bytes: Array("abc\0abcd\0abcde".utf8), flags: M.texts)], .init(shortestText: 5)), ["2009 ascii abcde"])
        XCTAssertEqual(try texts([.init(name: "__cstring", at: 0x2000, bytes: Array("abcd".utf8), flags: M.texts), .init(name: "__const", at: 0x2004, bytes: Array("efgh\0".utf8))]),
                       ["2000 ascii abcd"], "not over the end of the section")
    }

    func testTextsThatSomethingPointsTo() throws {
        let place = base + 0x3000
        func found(_ bytes: [UInt8], at offset: UInt64 = 0) throws -> [String] {
            try texts([.init(name: "__const", at: 0x3000, bytes: bytes), .init(name: "__data", at: 0x4000, bytes: M.bytes(place + offset))])
        }
        XCTAssertEqual(try found(Array("xxhello\0".utf8), at: 2), ["3002 ascii hello"])
        XCTAssertEqual(try found(Array("hello".utf8)), [], "no end: it may be anything")
        XCTAssertEqual(try found(Array("abc\0".utf8)), [])
        XCTAssertEqual(try found(Array("hello\0".utf16).flatMap { M.bytes($0) }), ["3000 utf16 hello"])
        XCTAssertEqual(try found([0x34, 0x4E, 0x35, 0x4F, 0x36, 0x50, 0x37, 0x51, 0, 0]), ["3000 ascii 4N5O6P7Q"], "the plain one first")
        XCTAssertEqual(try found([0x34, 0x8E, 0x35, 0x8F, 0x36, 0x90, 0x37, 0x91, 0, 0]), [], "any bytes are signs of some script")
        XCTAssertEqual(try found([1, 2, 3, 4, 5, 6, 7, 8, 0, 0]), [])
    }

    func testATextLongerThanTheLimit() throws {
        let piece = Int(ImageUsesLimit.piece), source = Array("first\0".utf8) + [UInt8](repeating: 0x62, count: 2 * piece) + Array("\0next".utf8)
        func read(_ bytes: [UInt8]) throws -> ImageUses {
            var maker = M(sections: [.init(name: "__cstring", at: 0x4000, bytes: [], flags: M.texts, size: UInt64(bytes.count))])
            maker.dataSize = 0xF_0000
            let memory = ImageMemory(FakeTarget([(base, Array(maker.build().prefix(0x4000)) + bytes)]))
            return try ImageUses(memory: memory, table: ImageTable(ImageHead(memory: memory, at: base), from: memory))
        }
        let long = try read(source)
        XCTAssertEqual(long.texts().rows.map { "\(R.hex($0.address)) \($0.length)" }, ["4000 5", "\(String(0x4000 + 7 + 2 * piece, radix: 16)) 4"])
        XCTAssertTrue(long.gaps.contains(.longText))
        // Over a border between two pieces, and not too long.
        let fits = try read([UInt8](repeating: 0x61, count: piece - 3) + Array("\0over the border\0".utf8))
        XCTAssertEqual(fits.texts().rows.map(\.length), [piece - 3, 15])
        XCTAssertFalse(fits.gaps.contains(.longText))
        // Pointed to, the limit is a shorter one.
        XCTAssertEqual(source.withUnsafeBytes { ImageUsesTexts.pointed($0, from: 6, shortest: 4, isEven: false)?.isLong }, true)
        XCTAssertEqual(source.withUnsafeBytes { ImageUsesTexts.pointed($0, from: 0, shortest: 4, isEven: true)?.length }, 5)
    }

    // MARK: Answers

    func testAnswersComeInPages() throws {
        let uses = try R.read(M(sections: [.init(name: "__text", at: 0x1000, bytes: M.words((0..<10).map { A.bl(0x1000 + $0 * 4, 0x1000 + $0 % 2 * 4) }), flags: M.code)],
                                starts: [0x1000]))
        let first = uses.users(of: base + 0x1000, limit: 2)
        XCTAssertEqual(R.lines(first), ["1000 1000 call", "1008 1000 call"])
        XCTAssertEqual([first.total, first.next], [5, 2])
        let last = uses.users(of: base + 0x1000, from: 4, limit: 2)
        XCTAssertEqual(R.lines(last), ["1020 1000 call"])
        XCTAssertNil(last.next)
        XCTAssertEqual(uses.count(of: base + 0x1000..<base + 0x1008), 10)
        XCTAssertEqual(uses.count(of: base + 0x1001..<base + 0x1004), 0)
        XCTAssertEqual(R.lines(uses.uses(in: base + 0x1004..<base + 0x100C)), ["1004 1004 call", "1008 1000 call"])
        for (from, limit) in [(-5, -5), (Int.max, 1), (0, .max), (10, 0)] { XCTAssertLessThanOrEqual(uses.users(of: base + 0x1000, from: from, limit: limit).rows.count, 5) }
        for address in [0, .max, base - 1, base + 0x100_0000] as [UInt64] { XCTAssertEqual(uses.users(of: address).total, 0) }
    }

    func testFunctionsThatTouchAndThoseNobodyCalls() throws {
        let uses = try R.read(library())
        XCTAssertEqual([0x1000, 0x100F, 0x1010, 0x102F, 0x1030, 0x1100, 0x2000].map { uses.function(at: base + $0)?.lowerBound }.map { $0.map { R.hex($0) } },
                       ["1000", "1000", "1010", "1020", nil, nil, nil])
        // 0x1000 has a jump from the next one; 0x1020 calls only itself.
        let page = uses.unusedFunctions(limit: 1), rest = uses.unusedFunctions(from: try XCTUnwrap(page.next), limit: 5)
        XCTAssertEqual((page.rows + rest.rows).map { R.hex($0.lowerBound) }, ["1010", "1020"])
        XCTAssertNil(rest.next)
    }

    /// A segment far behind another library, as in the shared cache: 32 bits are still enough.
    func testSegmentsFarApart() throws {
        var bytes = library().build()
        let mark = Array("__DATA\0\0\0\0\0\0\0\0\0\0".utf8), at = try XCTUnwrap((0..<0x1000).first { Array(bytes[$0..<$0 + 16]) == mark })
        bytes.replaceSubrange(at + 16..<at + 24, with: M.bytes(base + 0x20_0000_4000))
        let layout = try ImageUsesLayout(ImageHead(file: ImageFile(Data(bytes)), part: R.part))
        XCTAssertEqual(layout.number(of: base + 0x3FFF), 0x3FFF)
        XCTAssertEqual(layout.number(of: base + 0x20_0000_4001), 0x4001)
        XCTAssertNil(layout.number(of: base + 0x4000))
        XCTAssertEqual(layout.address(of: 0x4001), base + 0x20_0000_4001)
        // As far up as numbers go, and more than 32 bits tell.
        for (place, number) in [(at + 16, UInt64.max - 0x1_0000), (at + 24, 1 << 32)] {
            var wrong = bytes
            wrong.replaceSubrange(place..<place + 8, with: M.bytes(number))
            let head = try ImageHead(file: ImageFile(Data(wrong)), part: R.part)
            XCTAssertEqual(R.fault { _ = try ImageUsesLayout(head) }, .tooLarge)
        }
    }

    // MARK: Work

    /// Code of four pieces, with functions of 1 KB.
    private func large() throws -> (ImageMemory, ImageTable) {
        let size = 0xF_0000, start = base + 0x4000
        let words = (0..<size / 4).map { A.bl(start + UInt64($0) * 4, start + UInt64($0 * 7_919 % (size / 4)) * 4) }
        var maker = M(sections: [.init(name: "__text", at: 0x4000, bytes: [], flags: M.code, size: UInt64(size))], starts: stride(from: 0x4000, to: 0x4000 + UInt64(size), by: 1_024).map { $0 })
        maker.dataSize = UInt64(size)
        let file = maker.build()
        let memory = ImageMemory(FakeTarget([(base, Array(file.prefix(0x4000)) + M.words(words)), (base + 0x10_0000, Array(file.dropFirst(Int(M.tablesAt))))]))
        return (memory, try ImageTable(ImageHead(memory: memory, at: base), from: memory))
    }

    func testThreadsAndStopAndLimits() throws {
        let (memory, table) = try large()
        func read(_ settings: ImageUsesSettings, wanted: @escaping @Sendable () -> Bool = { true },
                  progress: @escaping @Sendable (ImageUsesProgress) -> Void = { _ in }) throws -> ImageUses {
            try ImageUses(memory: memory, table: table, settings: settings, isWanted: wanted, progress: progress)
        }
        let told = ImageUsesCounter(), one = try read(.init(threads: 1), progress: { told.add($0) }), four = try read(.init(threads: 4))
        XCTAssertEqual([one.count, one.functionCount], [0x3_C000, 960])
        XCTAssertEqual(one.gaps, [])
        XCTAssertTrue(one.rows == four.rows && one.order == four.order && one.texts == four.texts && one.slots == four.slots && one.gaps == four.gaps)
        XCTAssertEqual(told.all.map(\.done), [1, 2, 3, 4].map { min($0 * ImageUsesLimit.piece, 0xF_0000) })
        XCTAssertEqual(told.all.last?.total, 0xF_0000)
        // Over a limit: the first ones, the same for any number of threads, and it says so.
        for threads in [1, 4] {
            let few = try read(.init(threads: threads, references: 5_000))
            XCTAssertTrue(few.rows == Array(one.rows.prefix(5_000)))
            XCTAssertEqual(few.gaps, .references)
            let part = try read(.init(threads: threads, bytes: 600 << 10))
            XCTAssertTrue(part.rows == Array(one.rows.prefix(0x2_0000)))
            XCTAssertEqual(part.gaps, .bytes)
        }
        // Stopped when the first piece is ready: it is there, and no third one is begun.
        for threads in [1, 2] {
            let ready = ImageUsesCounter(), some = try read(.init(threads: threads), wanted: { ready.all.isEmpty }, progress: { ready.add($0) })
            XCTAssertEqual(some.gaps, .stopped)
            XCTAssertTrue(some.count > 0 && some.count <= 0x2_0000, "\(some.count)")
            var at = 0
            for row in some.rows {
                while at < one.rows.count, one.rows[at] != row { at += 1 }
            }
            XCTAssertLessThan(at, one.rows.count, "each is one of the whole result, in its order")
        }
        let never = try read(.init(threads: 2), wanted: { false })
        XCTAssertEqual([never.count, never.textCount], [0, 0])
        XCTAssertEqual(never.gaps, .stopped)
    }

    func testTheLimitOfTexts() throws {
        let maker = M(sections: [.init(name: "__cstring", at: 0x2000, bytes: Array("first\0second\0third\0".utf8), flags: M.texts)])
        let uses = try R.read(maker, .init(texts: 2))
        XCTAssertEqual(uses.textCount, 2)
        XCTAssertTrue(uses.gaps.contains(.texts))
        XCTAssertFalse(try R.read(maker, .init(texts: 3)).gaps.contains(.texts))
    }

    func testWhatIsMissingIsSaid() throws {
        var maker = library()
        maker.cryptID = 1
        let locked = try R.read(maker)
        XCTAssertTrue(locked.gaps.contains(.encrypted))
        XCTAssertFalse(R.lines(locked).contains { $0.hasSuffix("call") })
        // The program ends, or a page of it is not there.
        let slide: UInt64 = 0x4000, target = FakeTarget([(base + slide, Array(library(slide: slide).build().prefix(0x8000)) + [UInt8](repeating: 0, count: 0x8000))])
        let memory = ImageMemory(target), table = try ImageTable(ImageHead(memory: memory, at: base + slide), from: memory)
        target.spoil(page: base + slide + 0x4000)
        let part = try ImageUses(memory: memory, table: table)
        XCTAssertTrue(part.gaps.contains([.unreadable, .starts]))
        XCTAssertTrue(R.lines(part, base: base + slide).contains("1008 1100 call"))
        target.end()
        let gone = try ImageUses(memory: memory, table: table)
        XCTAssertTrue(gone.gaps.contains(.targetGone))
        XCTAssertEqual(gone.count, 0)
        XCTAssertEqual(Set(ImageUsesGaps.all.flatMap(\.words)).count, 13)
        XCTAssertEqual(Set(ImageUsesFault.allCases.map(\.words)).count, ImageUsesFault.allCases.count)
        XCTAssertEqual(R.fault { _ = try R.read(M(cpu: 7)) }, nil, "refused by the head already")
    }

    func testTheOrder() {
        for count in [0, 1, 5_000] {
            var random = PointerMapSeed(state: 8)
            let numbers = (0..<count).map { _ in UInt32.random(in: 0...(.max), using: &random) >> UInt32.random(in: 0..<30, using: &random) }
            XCTAssertTrue(ImageUsesOrder.sorted(numbers) == numbers.indices.sorted { (numbers[$0], $0) < (numbers[$1], $1) }.map { UInt32($0) })
        }
    }

    // MARK: Kept

    func testAKeptResultIsTheSame() throws {
        let uses = try R.read(library()), (_, table) = try R.table(library().build()), data = try uses.kept()
        XCTAssertTrue(R.all(try ImageUses(kept: data, for: table.head)) == R.all(uses))
        XCTAssertEqual(ImageUses.buildID(ofKept: data), table.head.buildID)
        XCTAssertTrue(R.all(try ImageUses(kept: (Data([1, 2, 3]) + data).dropFirst(3), for: table.head)) == R.all(uses), "a part of other bytes")
        for word in ["jumpHigh", "save.dat"] { XCTAssertNil(data.range(of: Data(word.utf8)), "a text of the program") }
    }

    func testAKeptResultOfAnotherLibraryOrVersion() throws {
        let data = try R.read(library()).kept()
        func fault(_ data: Data, _ maker: ImageUsesMaker) throws -> ImageUsesFault? {
            let (_, table) = try R.table(maker.build())
            return R.fault { _ = try ImageUses(kept: data, for: table.head) }
        }
        var other = library()
        other.uuid = Array(repeating: 9, count: 16)
        XCTAssertEqual(try fault(data, other), .otherLibrary)
        other.uuid = nil
        XCTAssertEqual(try fault(data, other), .noBuildID)
        XCTAssertEqual(R.fault { _ = try R.read(other).kept() }, .noBuildID)
        other = library()
        other.subtype = 2
        XCTAssertEqual(try fault(data, other), .otherLibrary)
        var bytes = data
        for version in [UInt8(1), 3] {
            bytes[8] = version
            XCTAssertEqual(try fault(bytes, library()), .otherVersion)
        }
        bytes[0] = 0
        XCTAssertEqual(try fault(bytes, library()), .notKept)
    }

    func testADamagedKeptResult() throws {
        let uses = try R.read(library()), data = try uses.kept(), (_, table) = try R.table(library().build())
        func fault(_ data: Data) -> ImageUsesFault? { R.fault { _ = try ImageUses(kept: data, for: table.head) } }
        for count in 0..<data.count { XCTAssertNotNil(fault(data.prefix(count)), "\(count)") }
        XCTAssertEqual(fault(data + [0]), .damaged)
        for at in 0..<data.count {
            var bytes = data
            bytes[at] ^= 0x40
            XCTAssertNotNil(fault(bytes), "\(at)")
        }
        // Changed on purpose, with a sum that is right: refused, or an answer that breaks nothing.
        func signed(_ at: Int, _ number: UInt32) -> Data {
            var bytes = data.dropLast(8)
            bytes.replaceSubrange(at..<at + 4, with: M.bytes(number))
            return bytes + Data(M.bytes(ImageUses.sum(bytes)))
        }
        for at in stride(from: 32, to: data.count - 11, by: 4) {
            for number in [UInt32.max, 0x7FFF_FFFF, 0, 1, uses.layout.total] {
                guard let read = try? ImageUses(kept: signed(at, number), for: table.head) else { continue }
                XCTAssertLessThanOrEqual(read.users(of: base..<base + 0x8000).rows.count + read.texts().rows.count + read.unusedFunctions().rows.count, 100)
                _ = [read.hint(of: base + 0x1000..<base + 0x1010), read.hint(of: base + 0x1020..<base + 0x1030)]
            }
        }
        for at in [48, 52, 56, 60, 64, 68] { XCTAssertEqual(fault(signed(at, .max)), .overLimit, "\(at)") }
        XCTAssertEqual(fault(signed(80, 0x8000)), .damaged, "a user that comes after the next")
        XCTAssertEqual(fault(signed(84, uses.layout.total)), .damaged, "a target outside")
        XCTAssertEqual(fault(signed(88, 5)), .damaged, "a kind that there is not")
    }

    // MARK: Real ones

    private func compare(_ file: ImageFile, _ part: ImagePart, _ table: ImageTable, _ uses: ImageUses, every: Int, below: UInt64 = .max, _ label: String) throws {
        let isIntel = part.processor == .x86_64, layout = uses.layout, source = ImageUsesBytes(source: file, head: table.head, part: part)
        var checked = 0, pairs = 0
        for number in stride(from: 0, to: table.starts.count, by: every) {
            guard let function = uses.function(at: table.starts[number]), function.count <= InstructionReader.mostBytes, function.upperBound - table.starts[0] < below else { continue }
            let read = try InstructionReader.read(source.at(function.lowerBound, function.count).bytes, at: function.lowerBound, as: isIntel ? .x86_64 : .arm64e)
            var wanted: [String] = [], own: [String] = [], last: Instruction?
            var from: Int? = 0
            while let at = from {
                let page = uses.uses(in: function, from: at, limit: 1_000)
                own += page.rows.map { "\($0.user) \($0.target) \($0.kind)" }
                from = page.next
            }
            for one in read {
                if one.kind == .unreadable, isIntel { break }
                if let target = one.target, layout.room(of: target)?.isCode == true, [.call, .jump, .conditionalJump].contains(one.kind) {
                    wanted.append("\(one.address) \(target) \(one.kind == .call ? "call" : one.kind == .jump ? "jump" : "conditionalJump")")
                }
                if let place = one.dataAddress, one.mnemonic != "adrp", layout.number(of: place) != nil { wanted.append("\(one.address) \(place) data") }
                // Two words that stand together and belong together.
                if !isIntel, let before = last, before.mnemonic == "adrp", let page = before.dataAddress, let base = before.registersWritten.first,
                   let memory = one.memory, memory.base == base, memory.index == nil, memory.writeBack == .none, ["ldr", "str", "ldrb", "ldrsw", "strb"].contains(one.mnemonic),
                   layout.number(of: page &+ UInt64(bitPattern: memory.distance)) != nil {
                    pairs += 1
                    XCTAssertTrue(own.contains("\(one.address) \(page &+ UInt64(bitPattern: memory.distance)) data"), "\(label) \(one.mnemonic) \(one.operands)")
                }
                last = one
            }
            XCTAssertEqual(Set(wanted).subtracting(own), [], label)
            let kinds = own.filter { !$0.hasSuffix("data") }
            XCTAssertEqual(kinds, wanted.filter { !$0.hasSuffix("data") }, label)
            checked += read.count
        }
        XCTAssertGreaterThan(checked, 100, label)
        if !isIntel { XCTAssertGreaterThan(pairs, 0, label) }
    }

    func testRealFilesAgainstTheInstructionReader() throws {
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice").path
        for path in ["/bin/ls", built] {
            let file = ImageFile(try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped))
            for part in try ImagePart.all(file) {
                let table = try ImageTable(ImageHead(file: file, part: part), from: file), uses = try ImageUses(file: file, part: part, table: table, settings: .init(threads: 4))
                XCTAssertEqual(uses.gaps, [], "\(path) \(part.processor) \(uses.gaps.words)")
                try compare(file, part, table, uses, every: 1, "\(path) \(part.processor)")
                XCTAssertGreaterThan(uses.textCount, 5)
                XCTAssertGreaterThan(uses.slots.count, 3)
                XCTAssertTrue(table.starts.contains { uses.hint(of: $0..<$0 + 64) != nil })
            }
        }
    }

    /// Time, memory and number on a big library of Xcode, and a sample of it against the instruction reader.
    func testHowLongABigLibraryTakes() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let chosen = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
        let url = URL(fileURLWithPath: chosen).deletingLastPathComponent().appendingPathComponent("SharedFrameworks/LLDB.framework/Versions/A/LLDB")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no such library: it comes with Xcode") }
        let file = ImageFile(try Data(contentsOf: url, options: .alwaysMapped)), clock = ContinuousClock()
        for part in try ImagePart.all(file) {
            let table = try ImageTable(ImageHead(file: file, part: part), from: file)
            // The instructions of Intel take long, one by one: a part of them tells enough.
            let bytes: UInt64 = part.processor == .x86_64 ? 16 << 20 : ImageUsesSettings.mostBytes
            @Sendable func held() -> UInt64 {
                var use = rusage_info_v4()
                _ = withUnsafeMutablePointer(to: &use) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
                return use.ri_phys_footprint
            }
            var results: [ImageUses] = []
            for threads in [1, 4] {
                let before = held(), asked = ImageUsesCounter(), steps = ImageUsesCounter(), start = clock.now
                var uses: ImageUses?
                let time = try clock.measure { uses = try ImageUses(file: file, part: part, table: table, settings: .init(threads: threads, bytes: bytes), isWanted: { asked.next() >= 0 }, progress: { steps.mark($0, held()) }) }
                let read = try XCTUnwrap(uses)
                print("MEASURED \(part.processor) \(threads) threads: \(time), \(read.count) references, \(read.textCount) texts, \(read.slots.count) slots, \(read.functionCount) functions,",
                      "\(read.bytes) bytes kept, held at most \(Int64(steps.most) - Int64(before)) more while reading, code ready after \(start.duration(to: steps.codeEnd ?? start)), texts begun after \(start.duration(to: steps.textStart ?? start)), asked \(asked.count) times, missing \(read.gaps.words)")
                results.append(read)
            }
            let first = try XCTUnwrap(results.first), last = try XCTUnwrap(results.last)
            XCTAssertTrue(first.rows == last.rows && first.order == last.order && first.texts == last.texts && first.gaps == last.gaps)
            var kinds: [UInt32: Int] = [:]
            for row in first.rows { kinds[row.kind, default: 0] += 1 }
            var data = Data(), again: ImageUses?
            let writing = try clock.measure { data = try first.kept() }, reading = try clock.measure { again = try ImageUses(kept: data, for: table.head) }
            XCTAssertTrue(again?.rows == first.rows)
            var users = 0, unused = 0
            let asking = clock.measure { for number in 0..<1_000 { users += first.users(of: table.starts[number * 7 % table.starts.count]).rows.count } }
            let looking = clock.measure { unused = first.unusedFunctions(limit: 1_000).rows.count }
            print("MEASURED kinds \(kinds.sorted { $0.key < $1.key }), file \(data.count) bytes, written \(writing), read \(reading), 1000 questions \(asking) for \(users), \(unused) unused \(looking)")
            try compare(file, part, table, first, every: 97, below: 8 << 20, "\(part.processor)")
        }
    }

    // MARK: The code itself

    func testNothingIsSaidOfAProgram() throws {
        let uses = try R.read(library())
        let things: [Any] = [uses, uses.users(of: base + 0x1000), uses.users(of: base + 0x1000).rows[0], uses.texts().rows[0], uses.hint(of: base + 0x1020..<base + 0x1030) as Any]
        for thing in things {
            for text in ["\(thing)", String(reflecting: thing)] { XCTAssertNil(text.firstMatch(of: /\d|open|close|__/), text) }
        }
    }
}

private struct ImageUsesNothing: ImageSource {
    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int { 0 }
}

private final class ImageUsesCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0, told: [ImageUsesProgress] = []
    var count: Int { lock.withLock { number } }
    var all: [ImageUsesProgress] { lock.withLock { told } }
    func next() -> Int { lock.withLock { number += 1; return number } }
    private(set) var most: UInt64 = 0, codeEnd: ContinuousClock.Instant?, textStart: ContinuousClock.Instant?
    /// Read when the work is over.
    func mark(_ one: ImageUsesProgress, _ held: UInt64) {
        lock.withLock {
            most = max(most, held)
            if one.stage == .code { codeEnd = .now } else if textStart == nil { textStart = .now }
        }
    }
    func add(_ one: ImageUsesProgress) { lock.withLock { told.append(one) } }
}
