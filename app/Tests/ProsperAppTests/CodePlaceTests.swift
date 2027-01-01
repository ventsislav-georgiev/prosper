import Foundation
import InstructionCore
import InstructionEncoderCore
@testable import InstructionLines
@testable import ProcessMemoryCore
import XCTest

/// Made-up memory: what lies in no piece cannot be read.
final class CodePlaceMemory: ImageSource, @unchecked Sendable {
    let pieces: [(start: UInt64, bytes: [UInt8])]
    private let lock = NSLock()
    private var count = 0

    init(_ pieces: [(start: UInt64, bytes: [UInt8])]) { self.pieces = pieces }

    var reads: Int { lock.withLock { count } }

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        lock.withLock { count += 1 }
        guard let own = pieces.first(where: { offset >= $0.start && offset - $0.start < UInt64($0.bytes.count) }) else { throw .unreadable }
        let from = Int(offset - own.start), size = min(buffer.count, own.bytes.count - from)
        own.bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[from..<from + size])) }
        return size
    }
}

/// The same bytes over and over: a large library that takes no room.
private struct CodePlaceRepeat: ImageSource {
    let start: UInt64, block: [UInt8]

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        var done = 0
        block.withUnsafeBytes { all in
            while done < buffer.count {
                let from = Int((offset - start + UInt64(done)) % UInt64(all.count)), size = min(all.count - from, buffer.count - done)
                UnsafeMutableRawBufferPointer(rebasing: buffer[done...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: all[from..<from + size]))
                done += size
            }
        }
        return done
    }
}

/// #3524: a place in code is found again in the next version, or it is said that it is not.
final class CodePlaceTests: XCTestCase {
    private static let start = InstructionReaderTests.start, codeAt = start + 0x1000
    private static let old = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, new = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private static let nop: UInt32 = 0xD503_201F

    /// One version of a library, all its code in one section.
    private struct Version {
        let library: CodeLibrary, memory: CodePlaceMemory

        init(_ bytes: [UInt8], _ build: UUID = CodePlaceTests.old, start: UInt64 = CodePlaceTests.start, as processor: InstructionProcessor = .arm64) {
            let code = start + 0x1000
            library = CodeLibrary(library: .named("libfoo.dylib"), build: build, processor: processor, start: start, code: [code..<code + UInt64(bytes.count)])
            memory = CodePlaceMemory([(code, bytes)])
        }

        init(words: [UInt32], _ build: UUID = CodePlaceTests.old, start: UInt64 = CodePlaceTests.start) { self.init(LineRig.arm(words), build, start: start) }

        func keep(_ address: UInt64) throws -> CodePlace { try CodePlaceSearch.keep(address, in: library, memory: memory) }
        func find(_ place: CodePlace) -> CodeFound { CodePlaceSearch.find(place, in: library, memory: memory) }
    }

    private func at(_ word: Int) -> UInt64 { Self.codeAt + UInt64(word * 4) }

    private func encode(_ text: String, at address: UInt64, to target: UInt64? = nil) throws -> UInt32 {
        try InstructionEncoder.encode(text, at: address, target: target).reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// `mov w9, #number`: no two are the same.
    private func filler(_ number: Int) -> UInt32 { 0x5280_0009 | UInt32(number & 0xFFFF) << 5 }

    private func pattern(_ place: CodePlace, file: StaticString = #filePath, line: UInt = #line) throws -> CodePattern {
        guard case .success(let pattern) = place.pattern else {
            XCTFail("no pattern", file: file, line: line)
            throw CodePatternLack.severalPlaces
        }
        return pattern
    }

    /// Of the instruction at the place alone.
    private func ownMask(_ place: CodePlace) throws -> [UInt8] {
        let pattern = try pattern(place)
        return Array(pattern.mask.dropFirst(pattern.offset).prefix(place.bytes.count))
    }

    private func refusal(_ address: UInt64, in library: CodeLibrary, _ memory: any ImageSource, isStopped: @escaping () -> Bool = { false }) -> CodePlaceRefusal? {
        do throws(CodePlaceRefusal) {
            _ = try CodePlaceSearch.keep(address, in: library, memory: memory, isStopped: isStopped)
            return nil
        } catch { return error }
    }

    // MARK: ARM

    /// The word of each kind, going `distance` bytes ahead of `address`.
    private func kinds(_ address: UInt64, _ distance: UInt64) throws -> [(name: String, word: UInt32, mask: UInt32)] {
        let target = address + distance, short = UInt32(distance / 4) << 5
        return [("b", try encode("b", at: address, to: target), 0xFC00_0000), ("bl", try encode("bl", at: address, to: target), 0xFC00_0000),
                ("b.eq", try encode("b.eq", at: address, to: target), 0xFF00_001F), ("cbz", try encode("cbz x1", at: address, to: target), 0xFF00_001F),
                ("cbnz", try encode("cbnz w2", at: address, to: target), 0xFF00_001F), ("tbz", try encode("tbz w3, #4", at: address, to: target), 0xFFF8_001F),
                ("tbnz", try encode("tbnz x3, #40", at: address, to: target), 0xFFF8_001F), ("adr", try encode("adr x0", at: address, to: target + 3), 0x9F00_001F),
                ("adrp", try encode("adrp x0", at: address, to: (address & ~0xFFF) + distance << 12), 0x9F00_001F),
                ("ldr x0, near", 0x5800_0000 | short, 0xFF00_001F), ("ldr q1, near", 0x9C00_0001 | short, 0xFF00_001F), ("ldrsw x1, near", 0x9800_0001 | short, 0xFF00_001F)]
    }

    func testEachMaskedKindIsFoundAfterItMovedBy4BytesAndBy1MB() throws {
        let old = try kinds(at(1), 0x400)
        for inserted in [1, 1 << 18] {
            let front = Array(repeatElement(LineRig.arm([Self.nop]), count: inserted).joined())
            let new = try kinds(at(1 + inserted), 0x1234)
            for (one, other) in zip(old, new) {
                XCTAssertNotEqual(one.word, other.word, one.name)
                let place = try Version(words: [filler(1), one.word, filler(2)]).keep(at(1)), pattern = try pattern(place)
                XCTAssertEqual(pattern.mask, LineRig.arm([.max, one.mask, .max]), one.name)
                XCTAssertEqual(pattern.bytes, LineRig.arm([filler(1), one.word & one.mask, filler(2)]), one.name)
                let update = Version(front + LineRig.arm([filler(1), other.word, filler(2)]), Self.new, start: Self.start)
                XCTAssertEqual(update.find(place), .found(at(1 + inserted)), "\(one.name), \(inserted)")
            }
        }
    }

    /// Two calls that go to different places are the same to a pattern.
    func testTheDistanceOfACallDoesNotTellItFromAnother() throws {
        let calls = [try encode("bl", at: at(0), to: at(400)), try encode("bl", at: at(2), to: at(900))]
        let place = try Version(words: [calls[0], filler(1), calls[1], filler(2)]).keep(at(2))
        XCTAssertEqual(try pattern(place).bytes.count, 12)
        let moved = try encode("bl", at: at(1), to: at(77))
        XCTAssertEqual(Version(words: [filler(1), moved, filler(2)], Self.new).find(place), .found(at(1)))
    }

    func testAChangedConstantIsNotFound() throws {
        for (old, new) in [("mov w1, #100", "mov w1, #101"), ("cmp w0, #5", "cmp w0, #6"), ("add x1, x2, #16", "add x1, x2, #24"), ("ldr x0, [x1, #16]", "ldr x0, [x1, #24]"),
                           ("str w0, [x1, #16]", "str w0, [x1, #20]"), ("ldp x0, x1, [sp, #16]", "ldp x0, x1, [sp, #32]")] {
            let place = try Version(words: [filler(1), try encode(old, at: at(1)), filler(2)]).keep(at(1))
            XCTAssertEqual(Set(try pattern(place).mask), [255], old)
            XCTAssertEqual(Version(words: [Self.nop, filler(1), try encode(new, at: at(2)), filler(2)], Self.new).find(place), .none, old)
            XCTAssertEqual(Version(words: [Self.nop, filler(1), try encode(old, at: at(2)), filler(2)], Self.new).find(place), .found(at(2)), old)
        }
    }

    /// The word of `user`, `last` the number of its words in `between` and around; whether its 12 bits are left out.
    private func isPartOfAnAddress(_ user: String, after between: [UInt32], line: UInt = #line) throws -> Bool {
        let page = try encode("adrp x8", at: at(1), to: (Self.start & ~0xFFF) + 0x9000), here = 2 + between.count
        let place = try Version(words: [filler(1), page] + between + [try encode(user, at: at(here)), filler(2)]).keep(at(here))
        let mask = try ownMask(place)
        XCTAssertTrue([LineRig.arm([0xFFC0_03FF]), LineRig.arm([.max])].contains(mask), "\(mask)", line: line)
        return mask == LineRig.arm([0xFFC0_03FF])
    }

    func testTheRestOfAnAddressBehindItsPageIsMasked() throws {
        for user in ["add x8, x8, #16", "ldr x0, [x8, #16]", "ldrb w0, [x8, #16]", "str x0, [x8, #16]", "ldr d0, [x8, #16]"] {
            XCTAssertTrue(try isPartOfAnAddress(user, after: []), user)
            XCTAssertTrue(try isPartOfAnAddress(user, after: [filler(3), Self.nop]), user)
        }
        XCTAssertFalse(try isPartOfAnAddress("add x8, x7, #16", after: []), "another register")
        XCTAssertFalse(try isPartOfAnAddress("ldp x0, x1, [x8, #16]", after: []))
        // Kept with the page, found with another page and another rest.
        let old = [filler(1), try encode("adrp x8", at: at(1), to: 0x1_0000_9000), try encode("add x8, x8, #16", at: at(2)), filler(2)]
        let new = [filler(5), filler(1), try encode("adrp x8", at: at(2), to: 0x1_0004_2000), try encode("add x8, x8, #2480", at: at(3)), filler(2)]
        XCTAssertEqual(Version(words: new, Self.new).find(try Version(words: old).keep(at(2))), .found(at(3)))
    }

    func testARegisterWrittenInBetweenEndsTheAddress() throws {
        let load = "ldr x0, [x8, #16]"
        for writer in ["mov x8, x1", "mov w8, w1", "add x8, x8, #32", "ldr x8, [x8, #32]", "ldr x8, [x1]", "ldr x1, [x8], #8", "ldr x1, [x8, #8]!", "ldp x1, x8, [sp]"] {
            XCTAssertFalse(try isPartOfAnAddress(load, after: [try encode(writer, at: at(2))]), writer)
        }
        for other in ["mov x7, x8", "str x8, [sp, #8]", "cmp x8, #0"] {
            XCTAssertTrue(try isPartOfAnAddress(load, after: [try encode(other, at: at(2))]), other)
        }
        XCTAssertFalse(try isPartOfAnAddress(load, after: [try encode("bl", at: at(2), to: at(50))]), "a call may write x8")
        XCTAssertFalse(try isPartOfAnAddress(load, after: [0xD400_1001]), "the system too")
        for away in [try encode("b", at: at(2), to: at(50)), 0xD65F_03C0] { XCTAssertFalse(try isPartOfAnAddress(load, after: [away]), "who comes behind a jump came another way") }
        // x19 comes back from a call as it was.
        let words = [filler(1), try encode("adrp x19", at: at(1), to: 0x1_0000_9000), try encode("bl", at: at(2), to: at(50)), try encode("ldr x0, [x19, #16]", at: at(3))]
        XCTAssertEqual(try ownMask(try Version(words: words).keep(at(3))), LineRig.arm([0xFFC0_03FF]))
    }

    // MARK: How much is taken in

    func testNeighboursAreTakenInUntilItIsTheOnlyOne() throws {
        let one = filler(9)
        // Before: 1 1 2; behind: 3 4 against 3 5.
        let words = [filler(1), filler(2), one, filler(3), filler(4), filler(1), filler(2), one, filler(3), filler(5)]
        let version = Version(words: words), last = try version.keep(at(7)), pattern = try pattern(last)
        XCTAssertEqual(pattern.bytes, LineRig.arm([one, filler(3), filler(5)]))
        XCTAssertEqual(pattern.offset, 0)
        XCTAssertEqual(Version(words: [Self.nop] + words, Self.new).find(last), .found(at(8)))
        let before = try self.pattern(try Version(words: [filler(6), one, filler(3), filler(4), filler(7), one, filler(3), filler(4), filler(8)]).keep(at(5)))
        XCTAssertEqual(before.bytes, LineRig.arm([filler(7), one, filler(3)]), "the shorter side")
        XCTAssertEqual(before.offset, 4)
    }

    /// The instruction alone is the only one in each of these.
    func testAPatternHasAtLeastThreeInstructions() throws {
        func run(_ count: Int, _ number: Int) throws -> [Int] {
            let pattern = try pattern(try Version(words: (1...count).map(filler)).keep(at(number)))
            return [pattern.offset / 4, pattern.bytes.count / 4]
        }
        XCTAssertEqual(try run(7, 3), [0, 3])
        XCTAssertEqual(try run(7, 0), [0, 3], "the very start")
        XCTAssertEqual(try run(7, 5), [1, 3])
        XCTAssertEqual(try run(7, 6), [2, 3], "the very end")
        XCTAssertEqual(try run(3, 1), [1, 3])
        XCTAssertEqual(try run(2, 0), [0, 2], "there are no more")
        XCTAssertEqual(try run(2, 1), [1, 2])
        XCTAssertEqual(try run(1, 0), [0, 1])
        // nop, nop; mov dword [rbx + 16], 100; mov ecx, 2; mov ecx, 3: the two before it are the fewest bytes.
        let intel = try pattern(try keepIntel("90 90", "c7 43 10 64 00 00 00", "b9 02 00 00 00 b9 03 00 00 00"))
        XCTAssertEqual([intel.offset, intel.bytes.count], [2, 9])
    }

    func testAnInstructionThatWentAndCameElsewhereIsNotFound() throws {
        let one = filler(9), place = try Version(words: [filler(1), one, filler(2), filler(3)]).keep(at(1))
        XCTAssertEqual(Version(words: [filler(1), filler(2), filler(3), filler(4), one, filler(5), filler(6)], Self.new).find(place), .none)
    }

    /// One other place has the same before it, another one the same behind it: only both sides together tell it.
    func testBothSidesTogether() throws {
        let (a, one, b) = (filler(1), filler(2), filler(3)), words = [a, one, filler(4), one, b, filler(5), a, one, b]
        let place = try Version(words: words).keep(at(7)), pattern = try pattern(place)
        XCTAssertEqual(pattern.bytes, LineRig.arm([a, one, b]))
        XCTAssertEqual(pattern.offset, 4)
        XCTAssertEqual(Version(words: words, Self.new).find(place), .found(at(7)))
    }

    func testNoneIsTheOnlyOne() throws {
        let version = Version(words: [UInt32](repeating: Self.nop, count: 80)), place = try version.keep(at(40))
        XCTAssertEqual(place.pattern, .failure(.severalPlaces))
        XCTAssertEqual(version.find(place), .found(at(40)), "the same version needs no pattern")
        XCTAssertEqual(Version(words: [UInt32](repeating: Self.nop, count: 80), Self.new).find(place), .noPattern(.severalPlaces))
        // 16 on a side, not 17.
        let run = (0..<33).map(filler), far = [filler(100)] + run + [filler(101)] + run + [filler(102)]
        XCTAssertEqual(try Version(words: far).keep(at(17)).pattern, .failure(.severalPlaces))
        XCTAssertEqual(try pattern(try Version(words: far).keep(at(16))).bytes.count, 17 * 4)
    }

    func testAWordThatCannotBeReadEndsTheRun() throws {
        let broken: UInt32 = 0xFFFF_FFFE, words = [filler(1), broken, filler(2), broken, filler(1), broken, filler(2), broken, filler(3)]
        XCTAssertEqual(try Version(words: words).keep(at(6)).pattern, .failure(.severalPlaces))
        let version = Version(words: words)
        XCTAssertEqual(refusal(at(1), in: version.library, version.memory), .noInstruction)
    }

    func testTheFirstAndTheLastInstruction() throws {
        let words = [filler(1), filler(2), filler(1), filler(3), filler(4), filler(3)], version = Version(words: words)
        for (place, bytes, offset) in [(0, [filler(1), filler(2), filler(1)], 0), (5, [filler(3), filler(4), filler(3)], 8)] {
            let kept = try version.keep(at(place)), pattern = try pattern(kept)
            XCTAssertEqual(pattern.bytes, LineRig.arm(bytes))
            XCTAssertEqual(pattern.offset, offset)
            XCTAssertEqual(Version(words: words, Self.new).find(kept), .found(at(place)))
        }
    }

    /// Two sections side by side: what goes over their border is no code that runs.
    func testARunNeverGoesOverTheEdgeOfASection() throws {
        let words = [filler(1), filler(2), filler(3), filler(2)], edge = at(2)
        let memory = CodePlaceMemory([(Self.codeAt, LineRig.arm(words))])
        func library(_ build: UUID, _ code: [Range<UInt64>]) -> CodeLibrary { CodeLibrary(library: .program, build: build, processor: .arm64, start: Self.start, code: code) }
        let two = library(Self.old, [edge..<at(4), Self.codeAt..<edge]), place = try CodePlaceSearch.keep(at(1), in: two, memory: memory)
        XCTAssertEqual(try pattern(place).bytes, LineRig.arm([filler(1), filler(2)]))
        XCTAssertEqual(CodePlaceSearch.find(place, in: library(Self.new, [Self.codeAt..<at(1), at(1)..<at(4)]), memory: memory), .none)
        // A piece that is named twice is one.
        XCTAssertEqual(CodePlaceSearch.find(place, in: library(Self.new, [Self.codeAt..<at(4), Self.codeAt..<at(3)]), memory: memory), .found(at(1)))
    }

    // MARK: How often it is found

    func testTwoPlacesAreBothToldAndNoneIsTaken() throws {
        let place = try Version(words: [filler(2)]).keep(at(0))
        XCTAssertEqual(Version(words: [filler(2), filler(3), filler(2)], Self.new).find(place), .several([at(0), at(2)], count: 2, isMore: false))
        XCTAssertEqual(Version(words: [filler(3)], Self.new).find(place), .none)
        let many = Version(words: [UInt32](repeating: filler(2), count: 30), Self.new).find(place)
        XCTAssertEqual(many, .several((0..<20).map(at), count: 30, isMore: false))
        for (count, isMore) in [(10_000, false), (10_001, true)] {
            XCTAssertEqual(Version(words: [UInt32](repeating: filler(2), count: count), Self.new).find(place), .several((0..<20).map(at), count: 10_000, isMore: isMore))
        }
    }

    func testAHitOverTheBorderOfTwoPiecesIsFoundOnce() throws {
        let run = [filler(1), filler(2), filler(3)], piece = CodeWalk.piece / 4
        let place = try Version(words: [filler(1), filler(2), filler(4), filler(5), filler(2), filler(3), filler(6)] + run).keep(at(8))
        XCTAssertEqual(try pattern(place).bytes, LineRig.arm(run))
        let empty = Array(repeatElement(LineRig.arm([Self.nop]), count: piece + 8).joined())
        for first in [piece - 3, piece - 2, piece - 1, piece] {
            var bytes = empty
            bytes.replaceSubrange(first * 4..<(first + 3) * 4, with: LineRig.arm(run))
            let version = Version(bytes, Self.new)
            XCTAssertEqual(version.find(place), .found(at(first + 1)), "\(first - piece)")
            XCTAssertEqual(version.memory.reads, 2)
            // And while a place is kept: the other one over the border is seen whole.
            bytes.replaceSubrange(0..<12, with: LineRig.arm(run))
            XCTAssertEqual(try pattern(try Version(bytes).keep(at(1))).bytes.count, (piece + 8 - first) * 4, "\(first - piece)")
        }
    }

    /// The same bytes, but no instruction begins there.
    func testOnARMOnlyEachFourthByteCounts() throws {
        let word = filler(2), place = try Version(words: [word]).keep(at(0))
        XCTAssertEqual(Version(words: [Self.nop & 0xFFFF | word << 16, word >> 16 | 0xD503_0000], Self.new).find(place), .none)
    }

    // MARK: The same version, other libraries

    func testTheSameVersionTellsWhenSomethingElseStandsThere() throws {
        let words = [filler(1), filler(2), filler(3)], place = try Version(words: words).keep(at(1))
        XCTAssertEqual(place.distance, 0x1004)
        XCTAssertEqual(place.library, .named("libfoo.dylib"))
        let far = Version(words: words, start: 0x7_0000_0000)
        XCTAssertEqual(far.find(place), .found(0x7_0000_1004))
        // The instruction stands elsewhere now: it is not looked for.
        XCTAssertEqual(Version(words: [filler(2), Self.nop, filler(3)]).find(place), .changed(at(1)))
        XCTAssertEqual(Version(words: [filler(1)]).find(place), .none)
    }

    func testAnotherProcessorIsSaid() throws {
        let bytes = LineRig.arm([filler(1), filler(2)]), place = try Version(bytes).keep(at(1))
        for (build, processor) in [(Self.new, InstructionProcessor.x86_64), (Self.old, .x86_64), (Self.new, .arm64e)] {
            XCTAssertEqual(Version(bytes, build, as: processor).find(place), .otherProcessor)
        }
        let none = CodeLibrary(library: .program, build: Self.new, processor: nil, start: Self.start, code: [Self.codeAt..<at(2)])
        XCTAssertEqual(CodePlaceSearch.find(place, in: none, memory: CodePlaceMemory([])), .otherProcessor)
        XCTAssertEqual(refusal(at(1), in: none, CodePlaceMemory([])), .otherProcessor)
    }

    func testWhatCannotBeKept() {
        let version = Version(words: [filler(1), filler(2)])
        XCTAssertEqual(refusal(at(2), in: version.library, version.memory), .notCode)
        XCTAssertEqual(refusal(0, in: version.library, version.memory), .notCode)
        XCTAssertEqual(refusal(at(0) + 2, in: version.library, version.memory), .noInstruction)
        XCTAssertEqual(refusal(at(0), in: version.library, CodePlaceMemory([])), .unread)
        let bare = CodeLibrary(library: .program, build: nil, processor: .arm64, start: Self.start, code: version.library.code)
        XCTAssertEqual(refusal(at(0), in: bare, version.memory), .noBuild)
    }

    /// One hit and a part that nobody could read: there may be a second one.
    func testAPartThatCannotBeReadLeavesItOpen() throws {
        let words = [filler(1), filler(2)], memory = CodePlaceMemory([(Self.codeAt, LineRig.arm(words))])
        func library(_ build: UUID) -> CodeLibrary {
            CodeLibrary(library: .program, build: build, processor: .arm64, start: Self.start, code: [Self.codeAt..<at(2), at(100)..<at(120)])
        }
        let place = try CodePlaceSearch.keep(at(1), in: library(Self.old), memory: memory)
        XCTAssertEqual(place.pattern, .failure(.unread))
        XCTAssertEqual(CodePlaceSearch.find(place, in: library(Self.old), memory: memory), .found(at(1)))
        XCTAssertEqual(CodePlaceSearch.find(try Version(words: words).keep(at(1)), in: library(Self.new), memory: memory), .unread)
        // As if a file said it: no end of all addresses is passed.
        let mad = CodeLibrary(library: .program, build: Self.new, processor: .arm64, start: Self.start, code: [Self.codeAt..<(.max)])
        XCTAssertEqual(CodePlaceSearch.find(try Version(words: words).keep(at(1)), in: mad, memory: memory), .unread)
    }

    func testStopAndProgress() throws {
        let bytes = [UInt8](repeating: 0, count: 3 * CodeWalk.piece) + LineRig.arm([filler(1)]), version = Version(bytes, Self.new), last = at(bytes.count / 4 - 1)
        let place = try Version(words: [filler(1)]).keep(at(0))
        var seen: [Double] = []
        XCTAssertEqual(CodePlaceSearch.find(place, in: version.library, memory: version.memory, progress: { seen.append($0) }), .found(last))
        XCTAssertEqual(seen.count, 4)
        XCTAssertEqual(seen, seen.sorted())
        XCTAssertEqual(seen.last ?? 0, 1, accuracy: 0.000_001)
        var asked = 0
        let before = version.memory.reads
        XCTAssertEqual(CodePlaceSearch.find(place, in: version.library, memory: version.memory, isStopped: { asked += 1; return asked > 2 }), .stopped)
        XCTAssertEqual(version.memory.reads - before, 2, "nothing is read behind the stop")
        XCTAssertEqual(refusal(last, in: version.library, version.memory, isStopped: { true }), .stopped)
    }

    // MARK: Intel

    private func keepIntel(_ before: String, _ own: String, _ after: String) throws -> CodePlace {
        let front = InstructionReaderTests.intel(before)
        return try Version(front + InstructionReaderTests.intel(own + " " + after), as: .x86_64).keep(Self.codeAt + UInt64(front.count))
    }

    func testEachMaskedKindOfIntel() throws {
        // mov eax, 1 before and mov ecx, 2 behind.
        let before = "b8 01 00 00 00", after = "b9 02 00 00 00"
        let rows: [(old: String, new: String, mask: String)] = [
            ("e8 10 00 00 00", "e8 44 33 02 00", "ff 00 00 00 00"), ("e9 10 00 00 00", "e9 44 33 02 ff", "ff 00 00 00 00"),
            ("eb 10", "eb f0", "ff 00"), ("74 10", "74 22", "ff 00"), ("0f 84 10 00 00 00", "0f 84 44 33 02 00", "ff ff 00 00 00 00"),
            ("e3 10", "e3 22", "ff 00"),
            ("48 8d 05 10 00 00 00", "48 8d 05 44 33 02 00", "ff ff ff 00 00 00 00"),                                  // lea rax, [rip + 16]
            ("8b 0d 10 00 00 00", "8b 0d 44 33 02 00", "ff ff 00 00 00 00"),                                           // mov ecx, [rip + 16]
            ("ff 15 10 00 00 00", "ff 15 44 33 02 00", "ff ff 00 00 00 00"),                                           // call [rip + 16]
            ("c7 05 10 00 00 00 10 00 00 00", "c7 05 44 33 02 00 10 00 00 00", "ff ff 00 00 00 00 ff ff ff ff"),       // mov dword [rip + 16], 16
            ("80 3d 10 00 00 00 07", "80 3d 44 33 02 00 07", "ff ff 00 00 00 00 ff"),                                  // cmp byte [rip + 16], 7
            ("f3 0f 10 05 10 00 00 00", "f3 0f 10 05 44 33 02 00", "ff ff ff ff 00 00 00 00"),                         // movss xmm0, [rip + 16]
            ("66 0f 38 17 05 10 00 00 00", "66 0f 38 17 05 44 33 02 00", "ff ff ff ff ff 00 00 00 00"),                // ptest xmm0, [rip + 16]
            ("c5 fc 10 05 10 00 00 00", "c5 fc 10 05 44 33 02 00", "ff ff ff ff 00 00 00 00"),                         // vmovups ymm0, [rip + 16]
            ("c4 e2 7d 18 05 10 00 00 00", "c4 e2 7d 18 05 44 33 02 00", "ff ff ff ff ff 00 00 00 00"),                // vbroadcastss ymm0, [rip + 16]
            ("62 f1 7c 48 10 05 10 00 00 00", "62 f1 7c 48 10 05 44 33 02 00", "ff ff ff ff ff ff 00 00 00 00"),       // vmovups zmm0, [rip + 16]
            ("0f 2d 05 05 05 05 05", "0f 2d 05 44 33 02 00", "ff ff ff 00 00 00 00"),                                  // a distance that looks like the byte before it
        ]
        for row in rows {
            let place = try keepIntel(before, row.old, after), pattern = try pattern(place), mask = [UInt8](repeating: 255, count: 5) + InstructionReaderTests.intel(row.mask) + [UInt8](repeating: 255, count: 5)
            XCTAssertEqual(pattern.mask, mask, row.old)
            XCTAssertEqual(pattern.bytes, zip(InstructionReaderTests.intel(before + row.old + after), mask).map { $0 & $1 }, row.old)
            for inserted in [1, 4, 1 << 20] {
                let update = [UInt8](repeating: 0x90, count: inserted) + InstructionReaderTests.intel(before + " " + row.new + " " + after)
                XCTAssertEqual(Version(update, Self.new, as: .x86_64).find(place), .found(Self.codeAt + UInt64(inserted + 5)), "\(row.old), \(inserted)")
            }
        }
    }

    func testAChangedConstantOfIntelIsNotFound() throws {
        // mov dword [rbx + 16], 100 and its changes; add rsp, 8.
        for (old, new) in [("c7 43 10 64 00 00 00", "c7 43 10 65 00 00 00"), ("c7 43 10 64 00 00 00", "c7 43 14 64 00 00 00"), ("48 83 c4 08", "48 83 c4 10")] {
            let place = try keepIntel("90", old, "90")
            XCTAssertEqual(Set(try pattern(place).mask), [255], old)
            XCTAssertEqual(Version(InstructionReaderTests.intel("90 90 " + new + " 90"), Self.new, as: .x86_64).find(place), .none, new)
        }
    }

    /// Nothing says where the instructions before a place begin.
    func testNeighboursOfIntelBeforeThePlace() throws {
        let call = "e8 10 00 00 00", one = "48 89 c3"                                                                 // mov rbx, rax
        let far = String(repeating: "48 8b 47 08 ", count: 200)                                                       // mov rax, [rdi + 8]
        let front = InstructionReaderTests.intel(far + "90 " + one + " 90 " + far + "b8 07 00 00 00 " + call)
        let bytes = front + InstructionReaderTests.intel(one + " 90 b8 05 00 00 00 " + call + " " + one + " 90 90")
        let place = try Version(bytes, as: .x86_64).keep(Self.codeAt + UInt64(front.count)), pattern = try pattern(place)
        XCTAssertEqual(pattern.bytes, InstructionReaderTests.intel("48 89 c3 90 b8 05 00 00 00"))
        // Behind it is all the same now: the call and the constant before it have to tell it.
        let same = front + InstructionReaderTests.intel(one + " 90 b8 05 00 00 00 " + call + " " + one + " 90 b8 05 00 00 00")
        // Read from its second byte on, "far" is other code without an end: what stands before the call is not certain, so it is left out.
        let kept = try Version(same, as: .x86_64).keep(Self.codeAt + UInt64(front.count)), run = try self.pattern(kept)
        XCTAssertEqual(run.offset, 0)
        XCTAssertEqual(run.bytes.count, 14)
        XCTAssertEqual(Version([0x90] + same, Self.new, as: .x86_64).find(kept), .found(Self.codeAt + UInt64(front.count) + 1))
        // Code that reads the same from any byte on after a few instructions: mov rax, [rdi + 8]; mov ebx, eax; movzx eax, al.
        let plain = InstructionReaderTests.intel(String(repeating: "48 8b 47 08 89 c3 0f b6 c0 ", count: 100) + "b8 07 00 00 00 " + call)
        let clear = plain + same[front.count...], sure = try Version(clear, as: .x86_64).keep(Self.codeAt + UInt64(plain.count)), both = try self.pattern(sure)
        XCTAssertEqual(both.offset, 10)
        XCTAssertEqual(both.bytes, InstructionReaderTests.intel("b8 07 00 00 00 e8 00 00 00 00 " + one))
        XCTAssertEqual(Version([0x90] + clear, Self.new, as: .x86_64).find(sure), .found(Self.codeAt + UInt64(plain.count) + 1))
        let end = InstructionReaderTests.intel("b8 07 00 00 00 " + call + " " + one + " b8 08 00 00 00 " + call + " " + one)
        let last = try self.pattern(try Version(end, as: .x86_64).keep(Self.codeAt + UInt64(end.count - 3)))
        XCTAssertEqual(last.bytes, InstructionReaderTests.intel("b8 08 00 00 00 e8 00 00 00 00 " + one))
        XCTAssertEqual(last.mask, InstructionReaderTests.intel("ff ff ff ff ff ff 00 00 00 00 ff ff ff"))
        XCTAssertEqual(last.offset, 10)
    }

    // MARK: A whole function

    /// 200 instructions as a compiler would lay them, with calls, pages and jumps that go elsewhere in each version.
    private func function(at first: Int, _ version: UInt64) throws -> [UInt32] {
        try (0..<200).map { number in
            let here = at(first + number), step = UInt64(number)
            switch number % 5 {
            case 0: return try encode("bl", at: here, to: here + 0x8000 * version + step * 64)
            case 1: return try encode("adrp x8", at: here, to: (here & ~0xFFF) + (version * 7 + step) << 12)
            case 2: return try encode("ldr x0, [x8, #\((step * 8 + version * 264) % 4096)]", at: here)
            case 3: return try encode("add w1, w1, #\((number * number * 7 + 3) % 61)", at: here)
            default: return try encode("cbz w0", at: here, to: here + 4 * (version * 3 + step))
            }
        }
    }

    func testAPlaceInALongFunctionIsFoundAfterAnUpdate() throws {
        let old = Version(words: (0..<20).map(filler) + (try function(at: 20, 1)))
        let inserted = 57, new = Version(words: (0..<(20 + inserted)).map { filler($0 + 300) } + (try function(at: 20 + inserted, 2)), Self.new)
        for number in [50, 99, 100, 101, 102, 104, 199] {
            let place = try old.keep(at(20 + number))
            XCTAssertGreaterThan(try pattern(place).bytes.count, 4, "\(number): alone it is one of 40")
            XCTAssertEqual(new.find(place), .found(at(20 + inserted + number)), "\(number)")
            let read = try JSONDecoder().decode(CodePlace.self, from: JSONEncoder().encode(place))
            XCTAssertEqual(new.find(read), .found(at(20 + inserted + number)), "\(number), from a file")
        }
    }

    // MARK: In a file

    func testAPlaceComesBackFromAFile() throws {
        let words = [filler(1), filler(2), filler(1), filler(3)], library = Version(words: words).library, memory = Version(words: words).memory
        let program = CodeLibrary(library: .program, build: Self.old, processor: .arm64, start: Self.start, code: library.code)
        let all = [try Version(words: words).keep(at(0)), try CodePlaceSearch.keep(at(2), in: program, memory: memory),
                   try Version(words: [UInt32](repeating: Self.nop, count: 80)).keep(at(40)), try keepIntel("90", "e8 01 00 00 00", "90")]
        for place in all { XCTAssertEqual(try JSONDecoder().decode(CodePlace.self, from: JSONEncoder().encode(place)), place) }
        XCTAssertEqual(all.map(\.library), [.named("libfoo.dylib"), .program, .named("libfoo.dylib"), .named("libfoo.dylib")])
    }

    func testABrokenPlaceIsRefused() throws {
        let words = [filler(1), filler(3)], place = try Version(words: words).keep(at(0))
        let whole = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(place)) as? [String: Any])
        func read(_ changes: [String: Any?]) -> CodePlace? {
            var all = whole
            for (key, value) in changes { all[key] = value }
            return (try? JSONSerialization.data(withJSONObject: all)).flatMap { try? JSONDecoder().decode(CodePlace.self, from: $0) }
        }
        XCTAssertEqual(read([:]), place)
        XCTAssertEqual(whole["pattern"] as? String, "29008052" + "69008052")
        let long = String(repeating: "ff", count: CodePattern.mostBytes + 1)
        let broken: [(String, [String: Any?])] = [
            ("no mask", ["mask": nil]), ("a short mask", ["mask": "ffffffff"]), ("a long mask", ["mask": "ffffffffffffffffffffffff"]),
            ("a mask without anything", ["mask": "0000000000000000"]), ("a mask no instruction has", ["mask": "ffffff00ffffffff"]), ("half a byte", ["mask": "fffffffffffffff"]),
            ("no hex", ["pattern": "2900805269008zz2"]), ("letters beyond ASCII", ["pattern": "2900805269008é2"]), ("empty", ["pattern": "", "mask": ""]), ("too long", ["pattern": long, "mask": long]),
            ("before the run", ["offset": -4]), ("behind the run", ["offset": 8]), ("far behind it", ["offset": Int.max]), ("the lowest", ["offset": Int.min]), ("inside an instruction", ["offset": 2]),
            ("another instruction there", ["offset": 4]), ("no number", ["offset": "0"]), ("no instruction", ["bytes": ""]), ("half an instruction", ["bytes": "2900"]),
            ("two instructions", ["bytes": "2900805269008052"]), ("no such processor", ["processor": "z80"]), ("masks of the other processor", ["processor": "x86_64", "mask": "ff0000ffffffffff"]),
            ("no build", ["build": "1"]), ("below the start", ["distance": -1]), ("an empty name", ["library": ""]), ("an endless name", ["library": String(repeating: "a", count: 5000)]),
            ("a pattern and none", ["lack": "severalPlaces"]), ("an unknown reason", ["lack": "x", "pattern": nil]), ("neither", ["pattern": nil]),
        ]
        for (name, changes) in broken { XCTAssertTrue(read(changes) == nil, name) }
        // The highest distance is a number like any other: it is in no code.
        let far = try XCTUnwrap(read(["distance": UInt64.max]))
        XCTAssertEqual(Version(words: words).find(far), .none)
        XCTAssertFalse(CodeAddressParts.isMask([0, 255], as: .x86_64))
        XCTAssertFalse(CodeAddressParts.isMask([255, 0, 0, 255], as: .x86_64))
        XCTAssertFalse(CodeAddressParts.isMask([255, 1], as: .x86_64))
        XCTAssertTrue(CodeAddressParts.isMask([255, 0, 0, 0, 0, 255, 0], as: .x86_64))
    }

    // MARK: A module, the words, the time

    func testOnlyTheCodeOfTheTextSegmentOfAModuleIsSearched() throws {
        var maker = ImageUsesMaker()
        maker.sections = [.init(name: "__text", at: 0x1000, bytes: LineRig.arm([filler(1), filler(2)]), flags: ImageUsesMaker.code),
                          .init(name: "__cstring", at: 0x1100, bytes: LineRig.arm([filler(2)]), flags: ImageUsesMaker.texts),
                          .init(name: "__more", at: ImageUsesMaker.dataAt, bytes: LineRig.arm([filler(2)]), flags: ImageUsesMaker.code)]
        let bytes = maker.build(), file = ImageFile(Data(bytes))
        let head = try ImageHead(file: file, part: ImagePart(offset: 0, size: UInt64(bytes.count), processor: .arm64))
        let module = ProgramModule(ProgramModuleFound(path: "/Users/example/libfoo.dylib", header: ImageUsesMaker.base), .success(head), bundle: nil)
        let library = CodeLibrary(module, as: .named("libfoo.dylib"))
        XCTAssertEqual(library.code, [ImageUsesMaker.base + 0x1000..<ImageUsesMaker.base + 0x1008])
        XCTAssertEqual(library.build, module.buildID)
        XCTAssertNotNil(library.build)
        XCTAssertEqual(library.processor, .arm64)
        XCTAssertEqual(library.start, ImageUsesMaker.base)
    }

    func testEachAnswerHasItsWords() {
        let english = Locale(identifier: "en_US")
        let found: [CodeFound] = [.found(1), .changed(1), .none, .several([1, 2], count: 2, isMore: false), .several([1], count: 10_000, isMore: true),
                                  .noPattern(.severalPlaces), .noPattern(.unread), .otherProcessor, .unread, .stopped]
        let texts = found.map { CodePlaceWords.text($0, locale: english) }
        XCTAssertEqual(Set(texts).count, found.count)
        XCTAssertEqual(texts[3], "Found in 2 places. Choose the right one.")
        XCTAssertEqual(texts[4], "Found in more than 10,000 places. Choose the right one.")
        XCTAssertEqual(Set(CodePlaceRefusal.allCases.map { CodePlaceWords.text($0) }).count, CodePlaceRefusal.allCases.count)
        for text in texts + CodePlaceRefusal.allCases.map({ CodePlaceWords.text($0) }) { XCTAssertTrue(text.hasSuffix("."), text) }
    }

    /// No limit: the time is written down for whoever wants to know.
    func testALargeLibraryIsGoneThroughOnce() throws {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15, block: [UInt8] = []
        block.reserveCapacity(1 << 20)
        for _ in 0..<(1 << 17) {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            for shift in 0..<8 { block.append(UInt8(truncatingIfNeeded: seed >> UInt64(shift * 8))) }
        }
        let size: UInt64 = 200 << 20, memory = CodePlaceRepeat(start: Self.codeAt, block: block)
        let library = CodeLibrary(library: .program, build: Self.new, processor: .arm64, start: Self.start, code: [Self.codeAt..<Self.codeAt + size])
        let place = try Version(words: [filler(1), try encode("bl", at: at(1), to: at(90)), filler(2), filler(3), try encode("bl", at: at(4), to: at(90)), filler(4)]).keep(at(4))
        let began = ContinuousClock.now
        XCTAssertEqual(CodePlaceSearch.find(place, in: library, memory: memory), .none)
        print("#3524: 200 MB in \(ContinuousClock.now - began)")
    }
}
