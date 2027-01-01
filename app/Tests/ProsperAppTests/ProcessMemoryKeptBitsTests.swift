import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import XCTest

/// #3457: runs of bits in the kept list, in its file and in a list of another program. Made-up bytes only; no program is read.
final class ProcessMemoryKeptBitsTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private static let counts = [1, 3, 8, 9, 64]

    private func bits(_ first: Int, _ count: Int) throws -> KeptBits { try XCTUnwrap(KeptBits(first: first, count: count)) }
    private func row(_ name: String, _ kind: KeptKind, _ address: UInt64 = 0x1000, choices: [KeptChoice] = []) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind, choices: choices))
    }
    /// Each first bit with each count.
    private func all(_ body: (KeptBits) throws -> Void) throws {
        for first in 0..<8 { for count in Self.counts { try body(try bits(first, count)) } }
    }
    /// The same bits, worked out one after the other: bit `n` of the run is on where `isOn` says so.
    private func bytes(_ bits: KeptBits, over there: [UInt8], _ isOn: (Int) -> Bool) -> [UInt8] {
        var out = there
        for n in 0..<bits.count {
            let at = bits.first + n
            if isOn(n) { out[at / 8] |= 1 << (at % 8) } else { out[at / 8] &= ~(1 << (at % 8)) }
        }
        return out
    }
    private func text(_ count: Int, _ isOn: (Int) -> Bool) -> String { String((0..<count).reversed().map { isOn($0) ? "1" : "0" }) }
    private func plan(_ undo: KeptUndo) throws -> KeptPlan {
        guard case .write(let plan) = undo else { throw XCTSkip("no values") }
        return plan
    }
    /// A list of one row that was read.
    private func list(_ kind: KeptKind, _ there: [UInt8], choices: [KeptChoice] = []) throws -> (KeptList, KeptID) {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("flags", kind, choices: choices)]).first)
        list.take([there], for: list.reads(for: [id]))
        return (list, id)
    }

    // MARK: the kind

    func testLimitsSizeAndMask() throws {
        XCTAssertTrue([(-1, 1), (8, 1), (0, 0), (0, 65), (0, -1), (.max, 1), (7, .max)].allSatisfy { KeptBits(first: $0.0, count: $0.1) == nil })
        XCTAssertEqual(try [(0, 1), (7, 1), (7, 2), (0, 8), (1, 8), (0, 64), (7, 64)].map { KeptKind.bits(try bits($0.0, $0.1)).size }, [1, 1, 2, 1, 2, 8, 9])
        try all { bits in XCTAssertEqual(bits.mask, bytes(bits, over: [UInt8](repeating: 0, count: bits.size)) { _ in true }, "\(bits)") }
    }

    // MARK: read, shown, written, undone

    func testEachRunIsShownWrittenAndUndoneAndItsNeighborsStay() throws {
        for back in [UInt8(0x00), 0xFF, 0xA5] {
            try all { bits in
                let kind = KeptKind.bits(bits), odd = { (n: Int) in n % 3 == 0 }, even = { (n: Int) in n % 3 != 0 }
                let there = bytes(bits, over: [UInt8](repeating: back, count: bits.size), odd), wanted = bytes(bits, over: there, even)
                var (list, id) = try list(kind, there)
                XCTAssertEqual(list.reads(for: [id]).pieces, [.init(address: 0x1000, size: bits.size)])
                XCTAssertEqual(list.text(of: id, locale: english), text(bits.count, odd), "\(bits)")
                let plan = try list.plan(text(bits.count, even), for: [id], locale: english), write = try XCTUnwrap(plan.writes.first)
                XCTAssertEqual(write.bytes, wanted, "\(bits) over \(back)")
                XCTAssertEqual(write.seen, there, "written only while all touched bytes are these")
                XCTAssertEqual(list.finish(plan, [id: .done(old: there)])?.changed, 1)
                XCTAssertEqual(list.text(of: id, locale: english), text(bits.count, even))

                let undo = try self.plan(list.undo())
                XCTAssertEqual(undo.writes.first?.bytes, there)
                XCTAssertEqual(undo.writes.first?.seen, wanted)
                list.finish(undo, [id: .done(old: wanted)])
                XCTAssertEqual(list.text(of: id, locale: english), text(bits.count, odd))
                XCTAssertEqual(try self.plan(list.redo()).writes.first?.bytes, wanted)
            }
        }
    }

    func testTypedAsInTheSearchButAllOfThem() throws {
        func typed(_ text: String, _ first: Int, _ count: Int) throws -> Result<[UInt8], KeptMiss> {
            let kind = KeptKind.bits(try bits(first, count))
            return Result { () throws(KeptMiss) in try KeptValue.change(text, own: [0xFF, 0xFF], kind: kind, show: .usual, locale: english) }
        }
        XCTAssertEqual(try typed(" 01 0 ", 7, 3), .success([0x7F, 0xFD]))
        for (text, miss) in [("01", KeptMiss.bitCount(3)), ("0101", .bitCount(3)), ("0?1", .notBit(at: 2)), ("0*1", .notBit(at: 2)), ("012", .notBit(at: 3)), ("+5", .notBit(at: 1)),
                             ("\u{0661}00", .notBit(at: 1)), ("", .typed(.empty)), ("  ", .typed(.empty)), (String(repeating: "1", count: 10_000), .bitCount(3))] {
            XCTAssertEqual(try typed(text, 7, 3), .failure(miss), text)
        }
        XCTAssertEqual(KeptWords.miss(.bitCount(3)), "This row has 3 bits: type all 3, the highest first.")
    }

    func testARowThatWasNeverReadIsNotWritten() throws {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("flags", .bits(try bits(3, 3)))]).first)
        let plan = try list.plan("101", for: [id], locale: english)
        XCTAssertEqual(plan.writes, [])
        XCTAssertEqual(plan.missed.map(\.reason), [.notRead])
    }

    func testWhatIsWrittenOnceMoreTakesTheNeighborsOfNow() throws {
        var (list, id) = try list(.bits(try bits(2, 3)), [0b0000_0001])
        let write = try XCTUnwrap(list.plan("111", for: [id], locale: english).writes.first)
        XCTAssertEqual(write.bytes, [0b0001_1101])
        let again = try list.again(write, typed: "111", over: [0b1000_0000], locale: english)
        XCTAssertEqual([again.bytes, again.seen], [[0b1001_1100], [0b1000_0000]])
    }

    /// Neighbors that changed since stay, once they were seen; until then the old bytes are what is expected, so nothing is written.
    func testUndoPutsBackOnlyItsOwnBits() throws {
        var (list, id) = try list(.bits(try bits(2, 3)), [0b0000_0001])
        list.finish(try list.plan("111", for: [id], locale: english), [id: .done(old: [0b0000_0001])])
        var unseen = list
        XCTAssertEqual(try plan(unseen.undo()).writes.first?.seen, [0b0001_1101])
        list.take([[0b1101_1100]], for: list.reads(for: [id]))
        let undo = try plan(list.undo()), write = try XCTUnwrap(undo.writes.first)
        XCTAssertEqual([write.bytes, write.seen], [[0b1100_0000], [0b1101_1100]])
        list.finish(undo, [id: .done(old: [0b1101_1100])])
        XCTAssertEqual(try plan(list.redo()).writes.first?.bytes, [0b1101_1100])

        // Our own bits are others by now: what we wrote is expected, and the program has the last word.
        var (other, row) = try self.list(.bits(try bits(2, 3)), [0b0000_0001])
        other.finish(try other.plan("111", for: [row], locale: english), [row: .done(old: [0b0000_0001])])
        other.take([[0b0000_0101]], for: other.reads(for: [row]))
        XCTAssertEqual(try plan(other.undo()).writes.first?.seen, [0b0001_1101])
    }

    func testNamesSortingAndWords() throws {
        let kind = KeptKind.bits(try bits(6, 3)), on = KeptChoice(value: "1 01", name: "On")
        let (named, id) = try list(kind, [0b0111_1111, 0b1111_1111], choices: [on])
        XCTAssertEqual(named.text(of: id, locale: english), "101")
        XCTAssertEqual(named.choice(of: id)?.name, "On", "whatever the neighbors are")
        let (fits, other) = try list(kind, [0b0111_1111, 0b1111_1110], choices: [on])
        XCTAssertEqual(fits.text(of: other, locale: english), "001")
        XCTAssertNil(fits.choice(of: other))

        var list = KeptList()
        let ids = try list.add([row("a", .bits(try bits(7, 2)), 0x10), row("b", .number(.uint8), 0x20), row("c", .bits(try bits(0, 2)), 0x30), row("d", .bits(try bits(1, 2)), 0x40)])
        list.take([[0x80, 0xFF], [2], [0xFC], [0x07]], for: list.reads(for: ids))
        // 3, 2, 0, 3
        XCTAssertEqual(list.ordered(ids, by: .value, locale: english).compactMap { list[$0]?.name }, ["c", "b", "a", "d"])
        XCTAssertEqual(list.ordered(ids, by: .kind, locale: english).compactMap { list[$0]?.name }, ["b", "c", "d", "a"])

        XCTAssertEqual(try [(3, 1), (0, 12)].map { KeptWords.kind(.bits(try bits($0.0, $0.1)), locale: english) }, ["1 bit, from bit 3", "12 bits, from bit 0"])
        XCTAssertEqual(try [1, 12].map { ScanWords.short(.bits(try bits(3, $0))) }, ["1 bit", "12 bits"])
        XCTAssertEqual(KeptShow.allCases.filter { $0.fits(kind) }, [.usual])
    }

    // MARK: file, copied rows, merge

    func testTheFileAndCopiedRowsThereAndBack() throws {
        var list = KeptList(), contents: [KeptContent] = []
        try all { contents.append(row("\($0)", .bits($0), 0x1000 + UInt64(contents.count) * 16)) }
        let ids = try list.add(contents), reads = list.reads(for: ids)
        list.take(reads.pieces.map { [UInt8](repeating: 0xFF, count: $0.size) }, for: reads)
        for values in [KeptFileValues.none, .numbers, .all] {
            let file = KeptFile(list, values: values), read = try KeptFile(reading: try file.written())
            XCTAssertEqual(read, file)
            XCTAssertEqual(read.lines.map(\.content), contents)
            XCTAssertEqual(read.values.count, values == .none ? 0 : contents.count)
        }
        // The neighbors, which are on in memory, are not in it.
        XCTAssertEqual(KeptFile(list, values: .all).values[0], [0x01])
        let written = String(decoding: try KeptFile(list, values: .all).written(), as: UTF8.self)
        XCTAssertTrue(written.contains("\"version\": 2") || written.contains("\"version\":2"), "a reader that knows no bits refuses it")
        XCTAssertEqual(try KeptText.read(KeptText.write(KeptFile(list).lines)).map(\.content), contents)
    }

    func testWrongNumbersAreRefused() throws {
        func reason(_ fields: String) -> KeptFileFault.Reason? {
            let text = "{\"format\": \"Process Lab list\", \"version\": 2, \"rows\": [{\"name\": \"a\", \"place\": \"10\", \(fields)}]}"
            do throws(KeptFileFault) { _ = try KeptFile(reading: Array(text.utf8)); return nil } catch { return error.reason }
        }
        XCTAssertNil(reason("\"type\": \"bits\", \"first\": 7, \"length\": 64, \"value\": \"\(String(repeating: "01", count: 32))\""))
        for (first, length, part) in [("8", "1", KeptFileFault.Part.first), ("-1", "1", .first), ("1.5", "1", .first), ("\"1\"", "1", .first), ("99999999999999999999", "1", .first),
                                      ("0", "0", .length), ("0", "65", .length), ("0", "-1", .length), ("0", "true", .length), ("0", "99999999999999999999", .length)] {
            XCTAssertEqual(reason("\"type\": \"bits\", \"first\": \(first), \"length\": \(length)"), .wrong(part), "\(first) \(length)")
        }
        XCTAssertEqual(reason("\"type\": \"bits\", \"length\": 1"), .missing(.first))
        XCTAssertEqual(reason("\"type\": \"bits\", \"first\": 1"), .missing(.length))
        XCTAssertEqual(reason("\"type\": \"bits\", \"first\": 1, \"length\": 1, \"ended\": true"), .wrong(.ended))
        for value in ["01", "0111", "0?1", "07"] { XCTAssertEqual(reason("\"type\": \"bits\", \"first\": 1, \"length\": 3, \"value\": \"\(value)\""), .wrong(.value), value) }
        for other in ["\"type\": \"int8\"", "\"type\": \"bytes\", \"length\": 4", "\"type\": \"group\""] {
            let whole = other.contains("group") ? "{\"format\": \"Process Lab list\", \"version\": 2, \"rows\": [{\"name\": \"a\", \"type\": \"group\", \"first\": 1}]}" : nil
            if let whole { XCTAssertThrowsError(try KeptFile(reading: Array(whole.utf8))) { XCTAssertEqual(($0 as? KeptFileFault)?.reason, .wrong(.first)) } }
            else { XCTAssertEqual(reason(other + ", \"first\": 1"), .wrong(.first), other) }
        }
        for words in ["bits", "bits 1", "bits 8 1", "bits 0 65", "bits 1 2 3", "bits a 1", "bits 1 a"] {
            XCTAssertThrowsError(try KeptText.read(KeptText.title + "1\n\"a\"; 10; \(words)"), words) { XCTAssertEqual(($0 as? KeptTextFault)?.reason, .bits, words) }
        }
    }

    func testOtherBitsOfTheSameAddressAreAnotherRow() throws {
        var mine = KeptList(), theirs = KeptList()
        try mine.add([row("a", .bits(try bits(0, 1)))])
        try theirs.add([row("a", .bits(try bits(0, 1))), row("a", .bits(try bits(1, 1))), row("a", .bits(try bits(0, 2)))])
        try mine.merge(try mine.merged(with: KeptFile(theirs)), .mine)
        XCTAssertEqual(mine.count, 3)
    }

    // MARK: a list of another program

    func testAForeignRowComesWithItsBits() throws {
        func row(_ start: Int?, _ length: Int?) -> ForeignRow {
            var row = ForeignRow(depth: 0)
            (row.name, row.kind, row.place, row.show) = ("flag", .bits(start: start, length: length), .at(.address(0x10)), .binary)
            return row
        }
        XCTAssertEqual(row(3, 2).content.data, KeptData(place: .address(0x10), kind: .bits(try bits(3, 2))))
        XCTAssertEqual(row(3, 2).marks, [.whichBits])
        var nowhere = row(3, 2)
        nowhere.place = .missing
        XCTAssertEqual(nowhere.marks, [.noAddress], "there are no bits to look at")
        for (start, length) in [(nil, 2), (3, nil), (8, 1), (0, 0), (0, 65)] as [(Int?, Int?)] {
            XCTAssertNil(row(start, length).content.data)
            XCTAssertEqual(row(start, length).marks, [.bits])
        }
    }

    /// #3495: until the person has said which bits are meant.
    private func foreign() throws -> KeptFile {
        var list = ForeignList(), flag = ForeignRow(depth: 0), number = ForeignRow(depth: 0)
        (flag.name, flag.kind, flag.place) = ("flag", .bits(start: 3, length: 2), .at(.address(0x10)))
        (number.name, number.kind, number.place) = ("number", .number(.int32), .at(.address(0x20)))
        list.rows = [flag, number]
        return list.file()
    }
    private func asking(_ list: KeptList) -> [String] { list.shown.compactMap { list[$0.id] }.filter(\.asksWhichBits).map(\.name) }

    func testForeignBitsAskToBeCheckedUntilSomeoneSaysWhichTheyAre() throws {
        let words = "Check which bits are meant before you change them."
        var list = KeptList()
        let ids = try list.open(foreign())
        let id = try XCTUnwrap(ids.first), number = try XCTUnwrap(ids.last), own = try XCTUnwrap(list.add([row("own", .bits(try bits(3, 2)), 0x30)]).first)
        XCTAssertEqual(asking(list), ["flag"])
        XCTAssertEqual([id, number, own].map { KeptWords.spoken($0, in: list, locale: english).contains(words) }, [true, false, false])
        // Another name is no look at the bits.
        try list.rename([id], to: "seen")
        var again = KeptList()
        try again.open(try KeptFile(reading: KeptFile(list).written()))
        XCTAssertEqual(asking(again), ["seen"], "after saving and loading")
        // The same bits, chosen by the person.
        try list.setKind([id], .bits(try bits(3, 2)))
        XCTAssertEqual(asking(list), [])
        XCTAssertEqual(try KeptFile(reading: KeptFile(list).written()).lines.map(\.content.extra), [KeptExtra(), KeptExtra(), KeptExtra()])
        _ = list.undo()
        XCTAssertEqual(asking(list), ["seen"])
        // By way of a number they are no longer those of the file.
        try list.setKind([id], .int8)
        try list.setKind([id], .bits(try bits(3, 2)))
        XCTAssertEqual(asking(list), [])
    }

    func testAddedBitsAskOnlyWhenTheyAreTheirs() throws {
        for (mine, choice, asks) in [((3, 2), .mine, false), ((3, 2), .theirs, false), ((0, 1), .mine, false), ((0, 1), .theirs, true)] as [((Int, Int), KeptMerge.Choice, Bool)] {
            var list = KeptList()
            try list.add([row("flag", .bits(try bits(mine.0, mine.1)), 0x10)])
            try list.merge(try list.merged(with: try foreign()), choice)
            XCTAssertEqual(asking(list), asks ? ["flag"] : [], "\(mine), \(choice)")
            XCTAssertEqual(list.count, 2)
        }
        // One that asks already, and the other list has a number there.
        var list = KeptList(), other = KeptList()
        let id = try XCTUnwrap(list.open(foreign()).first)
        try other.add([row("flag", .number(.int8), 0x10)])
        try list.merge(try list.merged(with: KeptFile(other)), .theirs)
        XCTAssertEqual(list[id]?.data?.kind, .number(.int8))
        XCTAssertEqual(list[id]?.extra, KeptExtra())
    }

    // MARK: holding

    func testAHoldLeavesTheNeighborsToTheProgram() throws {
        try all { bits in
            let there = [UInt8](repeating: 0, count: bits.size), want = bytes(bits, over: there) { $0 % 2 == 0 }
            var hold = MemoryHold(id: 1, address: 1, bytes: want, way: .onlyBits(bits.mask))
            XCTAssertTrue(MemoryHold.fits([hold]))
            let now = [UInt8](repeating: 0xFF, count: bits.size), new = bytes(bits, over: now) { $0 % 2 == 0 }
            XCTAssertEqual(hold.wanted(over: now), new == now ? nil : new, "\(bits)")
            XCTAssertNil(hold.wanted(over: new), "only its neighbors differ")
            XCTAssertEqual(hold.bytes, want)
            XCTAssertNil(hold.wanted(over: now + [0]))
        }
    }

    func testTheMaskIsCheckedAtBothEnds() throws {
        func hold(_ count: Int, _ mask: [UInt8]) -> LabCall { .hold([MemoryHold(id: 1, address: 1, bytes: [UInt8](repeating: 1, count: count), way: .onlyBits(mask))]) }
        for (call, fits) in [(hold(2, [0, 1]), true), (hold(1, [0xFF]), true), (hold(2, [1]), false), (hold(1, [1, 1]), false), (hold(2, [0, 0]), false), (hold(1, []), false), (hold(0, []), false)] {
            XCTAssertEqual(call.fits, fits, "\(call)")
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(LabWire.frame(.call(1, call)))
            if fits { XCTAssertEqual(try decoder.next(), .call(1, call)) } else { XCTAssertThrowsError(try decoder.next(), "\(call)") }
        }
    }
}
