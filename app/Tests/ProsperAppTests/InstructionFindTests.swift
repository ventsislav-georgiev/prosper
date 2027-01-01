import InstructionCore
@testable import InstructionLines
import XCTest

/// #3525: instructions found by their text, over made-up bytes.
final class InstructionFindTests: XCTestCase {
    private static let start: UInt64 = 0x1_0000_0000, page = 4_096
    private static let nop = LineRig.nop, ret: UInt32 = 0xD65F_03C0, move: UInt32 = 0xAA01_03E0, load: UInt32 = 0xF940_0008, add: UInt32 = 0x9100_0400

    private func fits(_ asked: String, _ text: String, line: UInt = #line) throws -> Bool {
        let all = try CodeFindText(asked)
        return try XCTUnwrap(all.lines.first, line: line).fits(CodeFindText.plain(text.utf8))
    }
    /// All of it, in the pieces it asks for and cut where pages end.
    private func walk(_ text: String, _ bytes: [UInt8], as processor: InstructionProcessor = .arm64, bad: Set<Int> = [], ranges: [ClosedRange<UInt64>]? = nil, most: Int = CodeFindWalk.most,
                      piece: Int = CodeFindWalk.piece, function: @escaping @Sendable (UInt64) -> UInt64? = { _ in nil }) throws -> (walk: CodeFindWalk, hits: [CodeFindHit]) {
        var walk = CodeFindWalk(try CodeFindText(text), in: ranges ?? [Self.start...Self.start + UInt64(bytes.count - 1)], as: processor, most: most, piece: piece, function: function)
        var hits: [CodeFindHit] = []
        while let range = walk.next {
            var parts: [(count: Int, bytes: [UInt8]?)] = [], at = Int(range.lowerBound - Self.start)
            let end = Int(range.upperBound - Self.start)
            while at <= end {
                let last = min(end, at | (Self.page - 1))
                parts.append((last - at + 1, bad.contains(at / Self.page) ? nil : Array(bytes[at...last])))
                at = last + 1
            }
            hits += try XCTUnwrap(walk.take(parts))
        }
        return (walk, hits)
    }
    private func places(_ hits: [CodeFindHit]) -> [Int] { hits.map { Int($0.address - Self.start) } }

    // MARK: one line

    func testTheSigns() throws {
        let text = "ldr x0, [x1, #0x10]"
        for asked in ["ldr", "x1", "[x1, #0x10]", "l*x1", "ldr x?, [", "^ldr", "#0x10]$", "^ldr x0, [x1, #0x10]$", "^*x1", "x1*$", "^ldr *]$", "*x1*", "?", "ld?"] { XCTAssertTrue(try fits(asked, text), asked) }
        for asked in ["str", "^x0", "^dr", "x1$", "x1*x0", "^ldr$", "ldr ??, [x2", "^?$", "[x1]"] { XCTAssertFalse(try fits(asked, text), asked) }
    }

    func testNeitherCaseNorBlanksCount() throws {
        for asked in ["LDR X0, [X1, #0X10]", "  ldr \t  x0,   [x1,   #0x10]  ", "ldr x0,[x1,#0x10]", "ldr x0 , [x1", "^  ldr", "0x10]  $"] { XCTAssertTrue(try fits(asked, "ldr x0, [x1, #0x10]"), asked) }
        XCTAssertFalse(try fits("ldrx0", "ldr x0, [x1]"), "a blank is none where there has to be one")
        XCTAssertTrue(try fits("x0,*x1", "mov x0, x1"))
        for asked in ["x0,?1", "x0, ?1", "x0,??"] { XCTAssertTrue(try fits(asked, "mov x0, x1"), asked) }
    }

    func testEachTextAgainstAPlainSearch() {
        /// Slow and simple.
        func slow(_ asked: ArraySlice<UInt8>, _ text: ArraySlice<UInt8>) -> Bool {
            guard let sign = asked.first else { return text.isEmpty }
            if sign == 0x2A { return slow(asked.dropFirst(), text) || !text.isEmpty && slow(asked, text.dropFirst()) }
            guard let own = text.first, sign == 0x3F || sign == own else { return false }
            return slow(asked.dropFirst(), text.dropFirst())
        }
        var seed: UInt64 = 3525
        func next(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(below))
        }
        for round in 0..<3_000 {
            let body = (0..<1 + next(6)).map { _ in ["a", "b", "*", "?"][next(4)] }.joined(), isStart = next(2) == 0, isEnd = next(2) == 0
            // Every second time longer than one word of bits.
            let long = round % 2 == 0 ? "" : String(repeating: "a", count: 62), text = long + (0..<next(8)).map { _ in ["a", "b"][next(2)] }.joined()
            guard let line = CodeFindText.Line((isStart ? "^" : "") + long + body + (isEnd ? "$" : "")) else { continue }
            let full = (isStart ? "" : "*") + long + body + (isEnd ? "" : "*")
            XCTAssertEqual(line.fits(Array(text.utf8)), slow(Array(full.utf8)[...], Array(text.utf8)[...]), "\(full) in \(text)")
        }
    }

    func testAMeanTextIsGoneThroughOnce() throws {
        let asked = String(repeating: "*a", count: 120) + "*b"
        let line = try XCTUnwrap(CodeFindText.Line(asked)), long = [UInt8](repeating: 0x61, count: 100_000)
        XCTAssertFalse(line.fits(long))
        XCTAssertTrue(line.fits(long + [0x62]))
    }

    func testWhatIsRefusedAndTheWords() {
        func why(_ text: String) -> CodeFindRefusal? {
            do throws(CodeFindRefusal) { _ = try CodeFindText(text) } catch { return error }
            return nil
        }
        XCTAssertEqual(why(""), .empty)
        XCTAssertEqual(why(" \n\t\n"), .empty)
        for text in ["*", " ** ", "^*$", "^", "$"] { XCTAssertEqual(why(text), .fitsAll(1), text) }
        XCTAssertEqual(why("ret\n*"), .fitsAll(2))
        XCTAssertEqual(why("ret\n\nret"), .emptyLine(2))
        XCTAssertTrue(why("\nret\n\n") == nil, "blank lines around it are nothing")
        XCTAssertTrue(why(String(repeating: "a", count: 256)) == nil)
        XCTAssertEqual(why("ret\n" + String(repeating: "a", count: 257)), .tooLong(2))
        XCTAssertTrue(why([String](repeating: "?", count: 8).joined(separator: "\n")) == nil)
        XCTAssertEqual(why([String](repeating: "?", count: 9).joined(separator: "\n")), .tooManyLines)
        for one in [CodeFindRefusal.empty, .emptyLine(2), .fitsAll(2), .tooLong(2), .tooManyLines] { XCTAssertTrue(CodeWords.refusal(one).hasSuffix(".") || one == .empty) }
        XCTAssertTrue(CodeWords.refusal(.tooLong(2)).contains("Line 2"))
    }

    // MARK: through memory

    func testItFindsWhatTheWindowShows() throws {
        let bytes = LineRig.arm([Self.nop, Self.move, Self.load, Self.ret]), found = try walk("MOV x0,x1", bytes)
        XCTAssertEqual(places(found.hits), [4])
        var pages = CodePages()
        let shown = pages.page(from: Self.start + 4, count: 1, memory: LineMemory(bytes, at: Self.start)).lines.map(\.text)
        XCTAssertEqual(found.hits.first?.lines(as: .arm64).map(\.text), shown)
        XCTAssertEqual(found.walk.done, 16)
        XCTAssertEqual(found.walk.all, 16)
    }

    func testSeveralLinesStandOneBehindTheOther() throws {
        let bytes = LineRig.arm([Self.move, Self.nop, Self.move, Self.ret, Self.move, Self.load, Self.ret]), found = try walk("mov\nret", bytes)
        XCTAssertEqual(places(found.hits), [8])
        XCTAssertEqual(found.hits.first?.lines(as: .arm64).map { String($0.text.prefix(3)) }, ["mov", "ret"])
        XCTAssertEqual(places(try walk("mov\n?\nret", bytes).hits), [0 + 16], "any one between them")
    }

    func testAnOverlappingStartIsNotLost() throws {
        let bytes = LineRig.arm([Self.move, Self.ret, Self.move, Self.ret, Self.move])
        XCTAssertEqual(places(try walk("mov\nret\nmov", bytes).hits), [0, 8])
        XCTAssertEqual(places(try walk("nop\nnop", LineRig.arm([Self.nop, Self.nop, Self.nop])).hits), [0, 4])
    }

    func testAHitOverTheBorderOfAPieceIsFoundOnce() throws {
        let edge = CodeFindWalk.piece
        var arm = LineRig.arm([UInt32](repeating: Self.nop, count: edge / 2))
        arm.replaceSubrange(edge - 4..<edge + 4, with: LineRig.arm([Self.move, Self.ret]))
        XCTAssertEqual(places(try walk("mov\nret", arm).hits), [edge - 4])
        for before in 0...70 {
            var intel = [UInt8](repeating: 0x90, count: 128)
            intel.replaceSubrange(80 - before..<80 - before + 6, with: [0xE8, 0, 0, 0, 0, 0xC3])
            for piece in [1, 7, 40, 64] {
                XCTAssertEqual(places(try walk("call", intel, as: .x86_64, piece: piece).hits), [80 - before], "at \(80 - before), \(piece) bytes each")
                XCTAssertEqual(places(try walk("call\nret", intel, as: .x86_64, piece: piece).hits), [80 - before])
                XCTAssertEqual(try walk("nop", intel, as: .x86_64, piece: piece).hits.count, 128 - 6)
            }
        }
    }

    func testIntelGoesOnOneByteBehindWhatIsNone() throws {
        XCTAssertEqual(places(try walk("^ret$", [0x06, 0xC3, 0x90], as: .x86_64).hits), [1])
        XCTAssertEqual(places(try walk("mov rbp, rsp", [0x55, 0x48, 0x89, 0xE5, 0xC3], as: .x86_64).hits), [1])
    }

    func testIntelBeginsAnewWhereAFunctionBegins() throws {
        let bytes: [UInt8] = [0xE8, 0x90, 0x90, 0xC3, 0x90, 0x90], start = Self.start
        XCTAssertEqual(places(try walk("ret", bytes, as: .x86_64).hits), [], "the call takes it")
        XCTAssertEqual(places(try walk("ret", bytes, as: .x86_64) { $0 < start + 3 ? start + 3 : nil }.hits), [3])
    }

    func testArmGoesInStepsOfFour() throws {
        let bytes = [0, 0] + LineRig.arm([Self.ret, Self.ret]) + [0, 0]
        XCTAssertEqual(places(try walk("ret", bytes).hits), [], "none begins at 2")
        XCTAssertEqual(places(try walk("ret", LineRig.arm([Self.nop, Self.ret, Self.ret]), ranges: [Self.start + 2...Self.start + 11]).hits), [4, 8])
    }

    func testWhatCannotBeReadIsSteppedOverAndCounted() throws {
        var bytes = LineRig.arm([UInt32](repeating: Self.nop, count: CodeFindWalk.piece / 2))
        let border = CodeFindWalk.piece / Self.page
        for place in [Self.page - 4, 2 * Self.page, (border + 1) * Self.page] { bytes.replaceSubrange(place..<place + 4, with: LineRig.arm([Self.ret])) }
        let found = try walk("ret", bytes, bad: [1, 5, border - 1, border])
        XCTAssertEqual(places(found.hits), [Self.page - 4, 2 * Self.page, (border + 1) * Self.page])
        XCTAssertEqual(found.walk.unread, 3, "one over the border of two pieces is one")
        XCTAssertEqual(places(try walk("ret\nret", bytes, bad: [1]).hits), [], "they are not side by side")
        // A call that is cut off by it.
        var intel = [UInt8](repeating: 0x90, count: 3 * Self.page)
        intel[Self.page - 2] = 0xE8
        XCTAssertEqual(places(try walk("0xe8", intel, as: .x86_64, bad: [1]).hits), [Self.page - 2])
    }

    func testAtMostSoManyAndItSaysSo() throws {
        let bytes = LineRig.arm([UInt32](repeating: Self.ret, count: 5))
        let over = try walk("ret", bytes, most: 4), just = try walk("ret", bytes, most: 5)
        XCTAssertEqual(over.hits.count, 4)
        XCTAssertTrue(over.walk.isFull)
        XCTAssertEqual(just.hits.count, 5)
        XCTAssertFalse(just.walk.isFull, "there is no more")
        XCTAssertEqual(CodeFindWalk.most, 100_000)
    }

    func testItStopsInAPiece() throws {
        var walk = CodeFindWalk(try CodeFindText("ret"), in: [Self.start...Self.start + 7], as: .arm64)
        XCTAssertTrue(walk.take([(8, LineRig.arm([Self.ret, Self.ret]))], stop: { true }) == nil)
    }

    func testWhatOfALibraryCanBeRead() throws {
        func check(_ wanted: [ClosedRange<UInt64>], _ readable: [ClosedRange<UInt64>], _ ranges: [ClosedRange<UInt64>], _ shut: Int, line: UInt = #line) {
            let found = CodeFindWalk.ranges(wanted, readable: readable)
            XCTAssertEqual(found.ranges, ranges, line: line)
            XCTAssertEqual(found.shut, shut, line: line)
        }
        check([10...19], [0...99], [10...19], 0)
        check([10...29], [0...19, 20...99], [10...29], 0)
        check([10...39], [0...19, 30...99], [10...19, 30...39], 1)
        check([10...39], [20...29], [20...29], 2)
        check([10...19], [], [], 1)
        check([30...39, 10...19], [0...99], [10...19, 30...39], 0)
        check([10...29, 20...39, 22...25], [0...99], [10...29, 30...39], 0)
        check([0...UInt64.max], [5...UInt64.max], [5...UInt64.max], 1)
        XCTAssertEqual(CodeFindWalk(try CodeFindText("ret"), in: [0...UInt64.max], as: .arm64).all, .max)
    }
}
