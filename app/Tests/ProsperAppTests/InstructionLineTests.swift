import Foundation
import InstructionCore
@testable import InstructionLines
import ProcessMemoryCore
import XCTest

/// #3412: lines and pages over made-up memory.
final class InstructionLineTests: XCTestCase {
    private let start = LineRig.start
    private func intel(_ hex: String) -> [UInt8] { InstructionReaderTests.intel(hex) }

    // MARK: Parts

    func testThePartsAreTheTextAndEachHasItsMeaning() throws {
        let rows: [(InstructionProcessor, [UInt8], String)] = [
            (.arm64, LineRig.arm([0xa9bf_7bfd]), "stp/instruction| /sign|x29/register|, /sign|x30/register|, [/sign|sp/register|, #/sign|-0x10/constant|]!/sign"),
            (.arm64, LineRig.arm([0x9400_0002]), "bl/instruction| #/sign|0x100000008/address"),
            (.arm64, LineRig.arm([0xb000_0000]), "adrp/instruction| /sign|x0/register|, #/sign|0x100001000/address"),
            (.arm64, LineRig.arm([0xf862_7820]), "ldr/instruction| /sign|x0/register|, [/sign|x1/register|, /sign|x2/register|, /sign|lsl/word| #/sign|3/constant|]/sign"),
            (.arm64, LineRig.arm([0xb7f8_0040]), "tbnz/instruction| /sign|x0/register|, #/sign|0x3f/constant|, #/sign|0x100000008/address"),
            (.arm64, LineRig.arm([LineRig.nop]), "nop/instruction"),
            (.arm64, [1, 2], ".byte/word| /sign|0x01/constant|, /sign|0x02/constant"),
            (.x86_64, intel("8b 45 f8"), "mov/instruction| /sign|eax/register|, /sign|dword/word| /sign|ptr/word| [/sign|rbp/register| - /sign|8/constant|]/sign"),
            (.x86_64, intel("e8 00 00 00 00"), "call/instruction| /sign|0x100000005/address"),
        ]
        for (processor, bytes, wanted) in rows {
            let one = try InstructionReaderTests.one(bytes, processor), line = CodeLine(one)
            XCTAssertEqual(line.parts.map { "\($0.text)/\($0.meaning.rawValue)" }.joined(separator: "|"), wanted)
            XCTAssertEqual(line.text, one.operands.isEmpty ? one.mnemonic : one.mnemonic + " " + one.operands)
            XCTAssertEqual(line.bytes, bytes)
        }
        for word in ["v0.8b", "w30", "xzr", "r8d", "xmm15", "al", "st", "cr3", "nzcv"] { XCTAssertTrue(CodeParts.isRegister(word), word) }
        for word in ["lsl", "ptr", "x32", "eq", "sxtw", "x", "ish", "r8q"] { XCTAssertFalse(CodeParts.isRegister(word), word) }
    }

    func testNothingOfALineIsInItsDescription() {
        var pages = CodePages()
        let page = pages.page(from: start, count: 1, memory: LineMemory(LineRig.arm([0x9400_0002])), names: LineNames(names: [start: "secret"]))
        XCTAssertEqual(page.lines.first?.hint?.text, "secret + 0x8")
        XCTAssertEqual("\(page) \(page.lines) \(String(describing: page.lines.first?.hint))", "CodePage [CodeLine] Optional(CodeHint)")
    }

    // MARK: Holes and ends

    /// Unreadable at the start, in the middle and at the end: one line each, whatever its size.
    func testAHoleIsOneLine() {
        let memory = LineMemory([
            .init(start: start, bytes: LineRig.arm([LineRig.nop, LineRig.nop]) + [UInt8?](repeating: nil, count: 4096) + LineRig.arm([0xd65f_03c0]), processor: .arm64),
            .init(start: start + 0x10_0000, bytes: LineRig.arm([LineRig.nop]), processor: .arm64),
        ])
        var pages = CodePages()
        let page = pages.page(from: 0x5000, count: 100, memory: memory)
        LineRig.check(page.lines)
        XCTAssertEqual(page.lines.map(\.text), ["??", "nop", "nop", "??", "ret", "??", "nop", "??"])
        XCTAssertEqual(page.lines.map(\.address), [0, start, start + 4, start + 8, start + 4104, start + 4108, start + 0x10_0000, start + 0x10_0004])
        XCTAssertEqual(page.lines.map(\.isReadable), [false, true, true, false, true, false, true, false])
        XCTAssertEqual(page.lines.last?.last, .max)
        XCTAssertTrue(page.next == nil && !page.isWaiting)
        let back = pages.page(before: start + 0x10_0000, count: 100, memory: memory)
        XCTAssertEqual(back.lines.map(\.address), page.lines.prefix(6).map(\.address))
        for middle in [start + 9, start + 2000, start + 4103] {
            XCTAssertEqual(pages.page(from: middle, count: 1, memory: memory).first, start + 8, "the line that holds the address")
        }
        XCTAssertEqual(pages.page(from: start + 6, count: 1, memory: memory).first, start + 4)
    }

    /// The end of a hole inside of a word: what is left of the word stands alone.
    func testAHoleThatCutsAWord() {
        let memory = LineMemory([UInt8?](repeating: nil, count: 6) + [UInt8?](repeating: 0x1f, count: 2) + LineRig.arm([LineRig.nop]).map { $0 })
        var pages = CodePages()
        let page = pages.page(from: start, count: 3, memory: memory)
        XCTAssertEqual(page.lines.map(\.text), ["??", ".byte 0x1f, 0x1f", "nop"])
        XCTAssertEqual(pages.page(from: start + 7, count: 1, memory: memory).first, start + 6)
        var other = CodePages()
        XCTAssertEqual(other.page(before: start + 8, count: 9, memory: memory).lines.map(\.address), [0, start, start + 6])
    }

    func testTheTopAndTheBottomOfAllAddresses() {
        for processor in [InstructionProcessor.arm64, .x86_64] {
            let words = processor == .x86_64 ? [UInt8](repeating: 0x90, count: 16) : LineRig.arm(Array(repeating: LineRig.nop, count: 4))
            let memory = LineMemory([.init(start: 0, bytes: words, processor: processor), .init(start: .max - 15, bytes: words, processor: processor)])
            var pages = CodePages()
            let each: UInt64 = processor == .x86_64 ? 1 : 4, count = Int(16 / each)
            let top = pages.page(from: .max, count: 50, memory: memory)
            XCTAssertEqual(top.lines.map(\.address), [.max - each + 1])
            XCTAssertNil(top.next)
            let back = pages.page(before: .max, count: 500, memory: memory)
            LineRig.check(back.lines)
            XCTAssertEqual(back.lines.count, count - 1 + 1 + count)
            XCTAssertEqual(back.first, 0)
            XCTAssertEqual(pages.page(before: 0, count: 5, memory: memory).lines.count, 0)
            XCTAssertEqual(pages.page(from: 0, count: 500, memory: memory).lines.count, 2 * count + 1)
        }
    }

    func testWhatIsStillLoadingEndsThePage() {
        let memory = LineMemory(LineRig.arm(Array(repeating: LineRig.nop, count: 8)))
        memory.late = [start + 14...start + 20]
        var pages = CodePages()
        let page = pages.page(from: start, count: 8, memory: memory)
        XCTAssertEqual(page.lines.count, 3)
        XCTAssertTrue(page.isWaiting)
        XCTAssertEqual(page.next, start + 12)
        let back = pages.page(before: start + 32, count: 8, memory: memory)
        XCTAssertEqual(back.lines.map(\.address), [start + 24, start + 28])
        XCTAssertTrue(back.isWaiting)
        memory.late = []
        XCTAssertEqual(pages.page(from: start, count: 8, memory: memory).lines.count, 8)
        // An instruction of Intel whose end is not here yet is not called unreadable.
        let other = LineMemory(intel("90 b8 01 00 00 00 c3"), as: .x86_64)
        other.late = [start + 3...start + 6]
        XCTAssertEqual(pages.page(from: start, count: 5, memory: other).lines.map(\.text), ["nop"])
    }

    // MARK: Back on Intel

    /// `mov eax, 0x90909090` over and over; seen from inside each one is four times `nop`.
    func testTheWayBackOnIntelFallsIntoStep() {
        let memory = LineMemory((0..<2000).flatMap { _ in intel("b8 90 90 90 90") }, as: .x86_64)
        var pages = CodePages()
        let page = pages.page(before: start + 5000, count: 100, memory: memory)
        XCTAssertEqual(page.lines.map(\.address), (900..<1000).map { start + $0 * 5 })
        XCTAssertEqual(Set(page.lines.map(\.text)), ["mov eax, 0x90909090"])
        XCTAssertEqual(pages.page(from: start + 5000 - 500, count: 100, memory: memory).lines, page.lines)
        for range in memory.asked { XCTAssertLessThan(range.upperBound - range.lowerBound, 4096) }
    }

    /// The person went into the middle of an instruction: the lines before end there all the same.
    func testTheWayBackEndsWhereTheLineBegins() {
        let memory = LineMemory(intel("c3 b8 90 90 90 90 c3"), as: .x86_64)
        var pages = CodePages()
        XCTAssertEqual(pages.page(from: start + 3, count: 9, memory: memory).lines.map(\.text), ["nop", "nop", "nop", "ret", "??"])
        let back = pages.page(before: start + 3, count: 9, memory: memory)
        LineRig.check(back.lines)
        XCTAssertEqual(back.lines.map(\.text), ["??", "ret", ".byte 0xb8", "nop"])
        XCTAssertEqual(pages.page(from: start, count: 9, memory: memory).lines.count, 8, "shown lines keep their place")
        pages.forget()
        XCTAssertEqual(pages.page(from: start, count: 9, memory: memory).lines.map(\.text), ["ret", "mov eax, 0x90909090", "ret", "??"])
    }

    /// Data before a function would swallow its first bytes.
    func testAKnownStartOfAFunctionIsTheStartOfALine() {
        let memory = LineMemory([UInt8](repeating: 0x90, count: 3000) + intel("b8 90 c3 90"), as: .x86_64)
        let names = LineNames(functions: [start + 3001...start + 3003])
        var pages = CodePages()
        XCTAssertEqual(pages.page(before: start + 3004, count: 3, memory: memory, names: names).lines.map(\.text), ["nop", "ret", "nop"])
        var other = CodePages()
        XCTAssertEqual(other.page(from: start + 3000, count: 4, memory: memory, names: names).lines.map(\.text), [".byte 0xb8", "nop", "ret", "nop"])
        var bare = CodePages()
        XCTAssertEqual(bare.page(before: start + 3004, count: 1, memory: memory).lines.map(\.text), ["nop"])
    }

    // MARK: Again

    func testOnlyWhatChangedIsReadAgain() {
        let memory = LineMemory(LineRig.arm(Array(repeating: LineRig.nop, count: 100)))
        var pages = CodePages()
        let first = pages.page(from: start, count: 100, memory: memory)
        XCTAssertEqual(pages.bytesDecoded, 400)
        XCTAssertEqual(pages.page(from: start, count: 100, memory: memory).lines, first.lines)
        XCTAssertEqual(pages.bytesDecoded, 400)
        memory.set(start + 200, LineRig.arm([0xd65f_03c0]))
        let third = pages.page(from: start, count: 100, memory: memory)
        XCTAssertEqual(pages.bytesDecoded, 404)
        XCTAssertEqual(third.lines.filter { $0.text != "nop" }.map(\.address), [start + 200])
    }

    /// A changed instruction that is longer runs over the next ones; behind them nothing moves.
    func testALongerInstructionOnIntel() {
        let memory = LineMemory([UInt8](repeating: 0x90, count: 200), as: .x86_64)
        var pages = CodePages()
        _ = pages.page(from: start, count: 200, memory: memory)
        let before = pages.bytesDecoded
        memory.set(start + 50, [0xb8])
        let page = pages.page(from: start, count: 100, memory: memory)
        LineRig.check(page.lines)
        XCTAssertEqual(page.lines.filter { $0.text != "nop" }.map(\.text), ["mov eax, 0x90909090"])
        XCTAssertEqual(page.lines.map(\.address), (0...50).map { start + $0 } + (55..<104).map { start + $0 })
        XCTAssertLessThanOrEqual(pages.bytesDecoded - before, 32)
    }

    func testTheOldLinesAreNotKeptForEver() {
        let memory = LineMemory(LineRig.arm(Array(repeating: LineRig.nop, count: 6000)))
        var pages = CodePages(), at: UInt64? = start
        while let here = at, here < start + 24_000 { at = pages.page(from: here, count: 500, memory: memory).next }
        XCTAssertEqual(pages.kept.count, CodeLimits.linesKept)
        XCTAssertEqual(pages.kept.last?.address, start + 23_996, "the nearest ones stay")
        XCTAssertEqual(pages.page(from: start, count: 9_999, memory: memory).lines.count, CodeLimits.linesPerPage)
        XCTAssertEqual(pages.kept.count, CodeLimits.linesKept)
        XCTAssertEqual(pages.kept.first?.address, start)
    }

    // MARK: Anything

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &+ 0x9e37_79b9_7f4a_7c15
            var z = (state ^ state >> 30) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ z >> 27) &* 0x94d0_49bb_1331_11eb
            return z ^ z >> 31
        }
    }

    func testRandomPagesHaveNoGapAndMeet() {
        var dice = Dice(state: 3412), pagesSeen = 0
        for processor in [InstructionProcessor.arm64e, .x86_64] {
            for round in 0..<500 {
                let base = [0, start, start + 3, UInt64.max - 2047][Int.random(in: 0..<4, using: &dice)]
                var bytes: [UInt8?] = (0..<2048).map { _ in UInt8.random(in: 0...255, using: &dice) }
                for _ in 0..<Int.random(in: 0...3, using: &dice) {
                    let from = Int.random(in: 0..<2048, using: &dice)
                    for place in from..<min(2048, from + Int.random(in: 1...200, using: &dice)) { bytes[place] = nil }
                }
                let memory = LineMemory(bytes, at: base, as: processor)
                func place() -> UInt64 { base + UInt64.random(in: 0...2047, using: &dice) }
                let starts = (0..<4).map { _ in place() }.sorted()
                let names = LineNames(names: [place(): "name"], functions: zip(starts, starts.dropFirst()).filter { $0 < $1 }.map { $0...($1 - 1) })
                let stop = CodeStop(at: place(), registers: ["x0": place(), "x1": .max, "rax": place(), "nzcv": 0, "rflags": 0])
                var pages = CodePages()
                for _ in 0..<2 {
                    let page = pages.page(from: place(), count: 30, memory: memory, names: names, stopped: stop)
                    let first = page.first ?? 0
                    let back = pages.page(before: first, count: 20, memory: memory, names: names, stopped: stop)
                    let both = back.lines + page.lines
                    LineRig.check(both)
                    XCTAssertEqual(pages.page(from: both.first?.address ?? 0, count: both.count, memory: memory, names: names).lines.map(\.address),
                                   both.map(\.address), "\(processor) \(round)")
                    XCTAssertEqual(CodeArrow.arrows(page.lines).count, page.lines.count { $0.target != nil }, "\(processor) \(round)")
                    pagesSeen += 3
                    memory.set(place(), [UInt8.random(in: 0...255, using: &dice)])
                }
                if (testRun?.failureCount ?? 0) > 0 { return }
            }
        }
        XCTAssertEqual(pagesSeen, 6_000, "every round ran")
    }

    /// Told, not judged: a busy machine turns no row red.
    func testHowLongAPageTakes() {
        let pair: [UInt32] = [0xb000_0000, 0x9100_4000, 0xf940_0401, 0x9400_0002, 0x5280_0540]
        let memory = LineMemory([.init(start: start, bytes: LineRig.arm((0..<20).flatMap { _ in pair }), processor: .arm64),
                                 .init(start: start + 4096, bytes: Array("some text\0".utf8) + [UInt8](repeating: 65, count: 100), processor: .arm64)])
        let names = LineNames(names: [start: "main"])
        let clock = ContinuousClock()
        var pages = CodePages(), lines = 0
        let first = clock.measure { lines = pages.page(from: start, count: 100, memory: memory, names: names).lines.count }
        let again = clock.measure { for _ in 0..<20 { _ = pages.page(from: start, count: 100, memory: memory, names: names) } }
        XCTAssertEqual(lines, 100)
        print("LINES first \(first), again \(again / 20)")
    }
}
