import Foundation
import InstructionCore
@testable import InstructionLines
import ProcessMemoryCore
import XCTest

/// #3412: jump lines beside a page, function steps, and lines as copied and as spoken text.
final class InstructionArrowTests: XCTestCase {
    private let start = LineRig.start

    /// `count` times nop, with a jump at some lines: from, to (counted from the page's first line), the word without distance.
    private func page(_ count: Int, _ jumps: [(Int, Int, UInt32)]) -> [CodeLine] {
        var words = Array(repeating: LineRig.nop, count: count)
        for (from, to, word) in jumps {
            let far = UInt32(bitPattern: Int32(to - from))
            words[from] = word | (word >> 24 == 0x54 ? (far & 0x7ffff) << 5 : far & 0x3ff_ffff)
        }
        var pages = CodePages()
        return pages.page(from: start, count: count, memory: LineMemory(LineRig.arm(words))).lines
    }
    private let b: UInt32 = 0x1400_0000, bl: UInt32 = 0x9400_0000, beq: UInt32 = 0x5400_0000

    func testFromWhereToWhere() {
        let all = CodeArrow.arrows(page(10, [(1, 3, b), (4, 2, beq), (5, 40, b), (6, -7, beq), (7, 7, b), (8, 9, bl)]))
        XCTAssertEqual(all.map(\.from), [1, 4, 5, 6, 7, 8])
        XCTAssertEqual(all.map(\.to), [.line(3), .line(2), .below, .above, .line(7), .line(9)])
        XCTAssertEqual(all.map(\.kind), [.always, .conditional, .always, .conditional, .always, .call])
        XCTAssertEqual(all.map(\.isUp), [false, true, false, true, false, false])
        XCTAssertEqual(CodeArrow.arrows([]), [])
        // Into the middle of a line it goes to that line.
        var pages = CodePages()
        let intel = pages.page(from: start, count: 3, memory: LineMemory(InstructionReaderTests.intel("eb 02 b8 90 90 90 90 c3"), as: .x86_64)).lines
        XCTAssertEqual(CodeArrow.arrows(intel).map(\.to), [.line(1)])
    }

    /// Pairs that would touch in one lane.
    private func clashes(_ all: [CodeArrow], _ count: Int) -> Int {
        func span(_ one: CodeArrow) -> ClosedRange<Int> {
            switch one.to {
            case .line(let to): min(one.from, to)...max(one.from, to)
            case .above: 0...one.from
            case .below: one.from...count - 1
            }
        }
        var found = 0
        for (at, one) in all.enumerated() {
            for other in all.dropFirst(at + 1) where one.lane == other.lane && span(one).overlaps(span(other)) && !one.isCrowded && !other.isCrowded { found += 1 }
        }
        return found
    }

    func testTheInnerOneIsNearer() {
        let nested = CodeArrow.arrows(page(10, [(0, 9, b), (1, 8, b), (2, 7, b), (3, 6, b)]))
        XCTAssertEqual(nested.map(\.lane), [3, 2, 1, 0])
        let apart = CodeArrow.arrows(page(10, [(0, 2, b), (3, 5, b), (6, 9, b)]))
        XCTAssertEqual(apart.map(\.lane), [0, 0, 0])
        let crossing = CodeArrow.arrows(page(10, [(0, 5, b), (3, 8, b)]))
        XCTAssertEqual(crossing.map(\.lane), [0, 1])
        let same = CodeArrow.arrows(page(10, [(0, 5, b), (2, 5, b)]))
        XCTAssertEqual(same.map(\.lane), [1, 0])
    }

    func testMoreJumpsThanLanes() {
        let lines = page(40, (0..<20).map { ($0, 39 - $0, b) })
        let all = CodeArrow.arrows(lines)
        XCTAssertEqual(all.count, 20)
        XCTAssertEqual(all.map(\.lane).max(), CodeLimits.lanes - 1)
        XCTAssertEqual(all.count { $0.isCrowded }, 20 - CodeLimits.lanes)
        XCTAssertEqual(all.filter { !$0.isCrowded }.map(\.from), Array(12..<20), "the short ones keep a lane of their own")
        XCTAssertEqual(clashes(all, 40), 0)
        XCTAssertEqual(CodeArrow.arrows(lines, lanes: 0).map(\.lane).max(), 0)
        let many = CodeArrow.arrows(page(100, (0..<100).map { ($0, ($0 * 37 + 11) % 130 - 15, $0 % 2 == 0 ? b : beq) }))
        XCTAssertEqual(many.count, 100)
        XCTAssertEqual(clashes(many, 100), 0)
    }

    // MARK: Functions

    func testFunctionSteps() {
        let names = LineNames(functions: [0x100...0x1ff, 0x200...0x23f, 0x400...0x4ff])
        XCTAssertEqual(CodeFunctions.function(at: 0x210, names: names), 0x200...0x23f)
        XCTAssertTrue(CodeFunctions.function(at: 0x300, names: names) == nil)
        XCTAssertEqual(CodeFunctions.next(after: 0x200, names: names), 0x400)
        XCTAssertTrue(CodeFunctions.next(after: 0x400, names: names) == nil)
        XCTAssertEqual(CodeFunctions.previous(before: 0x210, names: names), 0x200, "first to the start of its own")
        XCTAssertEqual(CodeFunctions.previous(before: 0x200, names: names), 0x100)
        XCTAssertTrue(CodeFunctions.previous(before: 0x100, names: names) == nil)
        XCTAssertTrue(CodeFunctions.function(at: 0x210, names: nil) == nil && CodeFunctions.next(after: 0, names: nil) == nil
            && CodeFunctions.previous(before: .max, names: nil) == nil)
        struct Wrong: CodeNames {
            func name(near address: UInt64) -> CodeName? { nil }
            func function(at address: UInt64) -> ClosedRange<UInt64>? { 1...2 }
            func functionStart(after address: UInt64) -> UInt64? { address }
            func functionStart(before address: UInt64) -> UInt64? { address }
        }
        XCTAssertTrue(CodeFunctions.function(at: 5, names: Wrong()) == nil && CodeFunctions.next(after: 5, names: Wrong()) == nil
            && CodeFunctions.previous(before: 5, names: Wrong()) == nil, "an answer that leads nowhere is none")
    }

    // MARK: Texts

    func testTheFourTexts() throws {
        let memory = LineMemory(LineRig.arm([0xd503_237f, 0x9100_4000]) + [nil, nil, nil, nil] + LineRig.arm([0xd65f_03c0])), pages = CodePages()
        func text(_ form: CodeCopy.Form) throws -> String { try CodeCopy.text(start + 5...start + 12, as: form, of: pages, memory: memory) }
        XCTAssertEqual(try text(.bytes), "00 40 00 91\n??\nc0 03 5f d6")
        XCTAssertEqual(try text(.instructions), "add x0, x0, #0x10\n??\nret")
        XCTAssertEqual(try text(.bytesAndInstructions), "0x100000004\t00 40 00 91\tadd x0, x0, #0x10\n0x100000008\t??\t??\n0x10000000c\tc0 03 5f d6\tret")
        XCTAssertEqual(try text(.addresses), "0x100000004\n0x100000008\n0x10000000c")
        XCTAssertEqual(pages.kept.count, 0)
    }

    func testACopyIsWholeOrRefused() throws {
        let count = CodeLimits.linesCopied + 1
        let memory = LineMemory(LineRig.arm(Array(repeating: LineRig.nop, count: count))), pages = CodePages()
        let last = start + UInt64(CodeLimits.linesCopied) * 4 - 1
        XCTAssertEqual(try CodeCopy.text(start...last, as: .addresses, of: pages, memory: memory).split(separator: "\n").count, CodeLimits.linesCopied)
        XCTAssertThrowsError(try CodeCopy.text(start...last + 1, as: .bytes, of: pages, memory: memory)) {
            XCTAssertEqual($0 as? CodeCopyRefusal, .tooManyLines(CodeLimits.linesCopied))
        }
        memory.late = [start + 40...start + 43]
        XCTAssertThrowsError(try CodeCopy.text(start...start + 60, as: .bytes, of: pages, memory: memory)) { XCTAssertEqual($0 as? CodeCopyRefusal, .stillLoading) }
        XCTAssertEqual(try CodeCopy.text(start...start + 39, as: .bytes, of: pages, memory: memory).split(separator: "\n").count, 10, "what loads lies behind it")
        for range in memory.asked { XCTAssertLessThan(range.upperBound - range.lowerBound, UInt64(CodeLimits.bytesAtOnce)) }
        let english = Locale(identifier: "en_US")
        XCTAssertEqual(CodeWords.refusal(.tooManyLines(20_000), locale: english), "At most 20,000 lines can be copied at once.")
        XCTAssertEqual(CodeWords.refusal(.stillLoading, locale: english), "Some of these lines have not been read yet.")
    }

    func testWhatIsSpoken() {
        var pages = CodePages()
        let lines = pages.page(from: start, count: 3, memory: LineMemory(LineRig.arm([0x9400_0002, 0x5280_0540])), names: LineNames(names: [start: "main"])).lines
        XCTAssertEqual(lines.map(\.spoken), ["0x100000000, bl #0x100000008, main + 0x8", "0x100000004, mov w0, #0x2a, 42", "0x100000008, cannot be read"])
    }
}
