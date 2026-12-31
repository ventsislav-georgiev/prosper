import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3398: a file that is not whole, or made to harm, gets an answer or a refusal in a counted number of steps. A number
/// that runs over would end the test program.
final class ProcessMemoryImageDamageTests: XCTestCase {
    private let good = ImageMaker().build()
    /// The whole good file takes under 5,000.
    private static let mostSteps = 60_000

    /// Asks every question of what could be read. Nil: refused.
    @discardableResult
    private func answer(_ bytes: [UInt8], inMemory: Bool = false, _ note: String = "") -> ImageTable? {
        let work = ImageWork { true }
        let source: any ImageSource = inMemory ? ImageMemory(ImageMaker.memory(bytes, slide: ImageRig.slide)) : ImageFile(Data(bytes))
        let reader = ImageReader(source: source, work: work), start = inMemory ? ImageMaker.base + ImageRig.slide : 0
        defer { XCTAssertLessThan(work.steps, Self.mostSteps, note) }
        guard let head = try? ImageHead(reader, at: start, part: inMemory ? nil : ImageRig.whole), let table = try? ImageTable(head, reader) else { return nil }
        for address in [0, 0x400, ImageMaker.base, ImageMaker.base + 0x410, ImageMaker.data + 9, .max] as [UInt64] {
            for address in [address, address &+ head.slide] {
                if let spot = head.spot(of: address) { XCTAssertEqual(head.address(of: spot), address, note) }
                _ = (table.near(address, within: .max)?.text, table.function(at: address), head.placeInFile(of: address))
            }
        }
        for name in table.names(0..<table.count) where !name.name.contains("\u{FFFD}") {      // bytes that are no text
            if let address = name.address { XCTAssertTrue(table.addresses(of: name.name).contains(address), note) }
        }
        XCTAssertEqual(table.numbers(holding: "")?.count, table.count, note)
        XCTAssertLessThan(table.bytes, 100_000, note)
        return table
    }

    /// The good file with a number of a load command changed; `word` counts from the command's first.
    private func changed(_ command: UInt32, _ word: Int, _ value: UInt32) throws -> [UInt8] {
        var bytes = good, at = 32
        while let number = bytes.image32(at), number != command { at += Int(try XCTUnwrap(bytes.image32(at + 4))) }
        withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(at + word * 4..<at + word * 4 + 4, with: $0) }
        return bytes
    }

    func testEveryLengthOfAFile() throws {
        XCTAssertEqual(answer(good)?.damage, [])
        for length in 0..<good.count {
            let table = answer(Array(good.prefix(length)), "cut at \(length)")
            if length < 32 { XCTAssertTrue(table == nil, "\(length)") }
            if length >= 0x400 {
                XCTAssertEqual(table?.head.segments.count, 4, "the segments still answer: \(length)")
                // The last text is of a name without a stub, which nobody reads.
                XCTAssertEqual(table?.damage.isEmpty, length >= good.count - "_never_called\0".utf8.count, "\(length)")
            }
        }
    }

    func testFiveThousandChangedBytes() {
        var random = PointerMapSeed(state: 3_398), refused = 0
        for number in 0..<5_000 {
            var bytes = good
            // Half of them in the load commands, where most of the numbers are.
            let at = number % 2 == 0 ? Int.random(in: 0..<0x400, using: &random) : Int.random(in: 0..<good.count, using: &random)
            let new = UInt8.random(in: 0...255, using: &random)
            bytes[at] = new
            if answer(bytes, inMemory: number % 4 > 1, "byte \(at) to \(new)") == nil { refused += 1 }
        }
        XCTAssertLessThan(refused, 500, "most of them can still say something")
    }

    func testCountsAtTheirWorst() throws {
        // Each number of the tables' load commands; what the other tables say is not touched.
        let places: [(UInt32, Int, ImageDamage.Part)] = [
            (0x2, 2, .names), (0x2, 3, .names), (0x2, 4, .names), (0xB, 14, .stubs), (0x8000_0033, 2, .exports), (0x8000_0033, 3, .exports),
            (0x26, 2, .starts), (0x26, 3, .starts)]
        for (command, word, part) in places {
            for value in [.max, .max - 15, 0x8000_0000, 0x7FFF_FFFF, 0x1000_0000] as [UInt32] {
                for inMemory in [false, true] {
                    let table = answer(try changed(command, word, value), inMemory: inMemory, "\(part) \(word) \(value)")
                    XCTAssertEqual(table?.head.segments.count, 4)
                    XCTAssertTrue(table?.damage.contains { $0.part == part } == true, "\(part) \(word) \(value) \(inMemory)")
                    if part != .exports { XCTAssertEqual(table?.addresses(of: "_only_exported").count, 1) }
                    if part != .names, part != .stubs { XCTAssertEqual(table?.addresses(of: "_malloc").count, 1) }
                    if part != .starts { XCTAssertTrue(table?.starts.contains(0x1_0000_0500 &+ (table?.head.slide ?? 0)) == true) }
                }
            }
        }
        // Addresses and sizes of 64 bits, of the segment and of its first section: words of the segment's command.
        for word in [6, 8, 10, 12, 26, 28] {
            for value in [.max, .max - 1, 1 << 63, UInt64(UInt32.max)] as [UInt64] {
                var bytes = good
                let text = 32 + 72 + word * 4                // after the head and the first segment
                withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(text..<text + 8, with: $0) }
                for inMemory in [false, true] { answer(bytes, inMemory: inMemory, "word \(word) \(value)") }
            }
        }
        // More symbols than the limit, though the file could hold them.
        XCTAssertEqual(answer(try changed(0x2, 3, ImageLimit.symbols + 1))?.damage, [ImageDamage(.names, .overLimit)])
    }

    // MARK: The tree of exported names

    private func reasons(_ trie: [UInt8]) -> Set<ImageDamage.Reason> {
        var maker = ImageMaker()
        maker.trie = trie
        let table = answer(maker.build(), "tree")
        XCTAssertEqual(table?.addresses(of: "_malloc").count, 1, "the other tables are whole")
        return Set(table?.damage.filter { $0.part == .exports }.map(\.reason) ?? [])
    }

    func testATreeInACircle() {
        XCTAssertEqual(reasons([0, 1, 95, 0, 0]), [.circle], "to itself")
        XCTAssertEqual(reasons([0, 1, 0, 0]), [.circle], "without a letter")
        XCTAssertEqual(reasons([0, 1, 97, 0, 5, 0, 2, 98, 0, 0, 99, 0, 5]), [.circle], "over two")
        XCTAssertEqual(reasons([0, 2, 97, 0, 8, 98, 0, 8, 0, 0]), [.circle], "two ways to one place")
    }

    func testATreeThatIsNotWhole() {
        XCTAssertEqual(reasons([0]), [.cutOff])
        XCTAssertEqual(reasons([0, 1, 97]), [.cutOff], "a letter without an end")
        XCTAssertEqual(reasons([0, 1, 97, 0]), [.cutOff])
        XCTAssertEqual(reasons([0, 1, 97, 0, 0x7F]), [.outside])
        XCTAssertEqual(reasons([9, 0]), [.cutOff], "says more than there is")
        XCTAssertEqual(reasons([UInt8](repeating: 0xFF, count: 40)), [.cutOff], "a number without an end")
        XCTAssertEqual(reasons([0, 1, 97, 0, 5, 3, 0, 0xFF, 0x7F, 0]), [.contradiction], "a place outside of every segment")
    }

    /// A hundred places, each one byte behind the other, that all claim the same 50,000 letters. Only the count of the bytes
    /// used ends that: without it the work would grow with the square of the size (`answer` counts the steps).
    func testPlacesThatShareTheirBytes() {
        var trie: [UInt8] = [0, 100]
        for number in 0..<100 {
            let place = 502 + number
            trie += [97, 0, UInt8(place & 0x7F) | 0x80, UInt8(place >> 7 & 0x7F) | 0x80, 0]
        }
        XCTAssertEqual(trie.count, 502)
        trie += [UInt8](repeating: 1, count: 50_000)
        trie += [0, 0]
        XCTAssertTrue(reasons(trie).contains(.contradiction))
    }

    func testANameOfTheLongestAndOneLonger() {
        for count in [ImageLimit.name, ImageLimit.name + 1] {
            let wanted: Set<ImageDamage.Reason> = count > ImageLimit.name ? [.overLimit] : []
            var maker = ImageMaker(), next: [UInt8] = [0, 1]
            next += [UInt8](repeating: 97, count: count)
            next.append(0)
            next += ImageMaker.number(UInt64(next.count + 3))
            next += [3, 0, 0x80, 0x08, 0]            // its end: exported, 0x400 from the head
            maker.trie = next
            let bytes = maker.build(), file = ImageFile(Data(bytes))
            let table = try? ImageTable(ImageHead(file: file, part: ImageRig.whole), from: file)
            XCTAssertEqual(Set(table?.damage.map(\.reason) ?? [.cutOff]), wanted, "\(count)")
            XCTAssertEqual(table?.addresses(of: String(repeating: "a", count: count)).count, wanted.isEmpty ? 1 : 0)
        }
    }
}
