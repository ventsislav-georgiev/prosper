import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import XCTest

/// #3435: several values that stand together, against a slow search that tries every way, and their line of text.
final class ProcessMemoryScanTogetherTests: XCTestCase {
    private typealias Dice = ProcessMemoryScanAllTests.Dice
    private static let start: UInt64 = 0x10000

    /// Small pieces, so that there are many borders.
    private func settings(piece: Int = 64) -> ScanSettings {
        var settings = scanSettings(tempDir())
        settings.pieceSize = piece
        return settings
    }

    private func session(_ bytes: [UInt8], piece: Int = 64) -> ScanSession {
        ScanSession(memory: FakeTarget([(Self.start, bytes)]), settings: settings(piece: piece))
    }

    /// Where each value of each hit lies, gaps left out.
    private func hits(_ session: ScanSession, _ bytes: [UInt8], line: UInt = #line) throws -> [[Int]] {
        try (session.result?.places(from: 0, limit: .max) ?? []).map { place in
            guard case .parts(let parts)? = place.detail else { XCTFail("no parts", line: line); return [] }
            let at = parts.map { Int(place.address - Self.start) + $0.distance }
            XCTAssertEqual(at.min(), Int(place.address - Self.start), "the place is that of the first", line: line)
            XCTAssertEqual(place.bytes, zip(at, parts).flatMap { bytes[$0..<$0 + $1.count] }, line: line)
            return at
        }
    }

    // MARK: Against a slow search

    /// One value as this test understands it, beside its word.
    private struct Wanted {
        let word: String, size: Int
        var isNumber = true, isGap = false, root: Int?
        let fits: ([UInt8]) -> Bool
    }

    private func value(_ dice: inout Dice, _ index: Int, _ before: [Wanted], loose: Bool) -> Wanted {
        let number = UInt8.random(in: 0...3, using: &dice)
        func low(_ bytes: [UInt8]) -> Int { bytes.reversed().reduce(0) { $0 << 8 | Int($1) } }
        switch Int.random(in: 0..<9, using: &dice) {
        case 0, 1: return Wanted(word: "1:\(number)", size: 1) { $0 == [number] }
        case 2: return Wanted(word: "2:\(Int(number) * 257)", size: 2) { $0 == [number, number] }
        case 3: return Wanted(word: "2R:1-300", size: 2) { (1...300).contains(low($0)) }
        case 4: return Wanted(word: "1:*", size: 1) { _ in true }
        case 5: return Wanted(word: "B:'0\(number) ?1'", size: 2, isNumber: false) { $0[0] == number && $0[1] & 15 == 1 }
        case 6: return Wanted(word: "1R:1-2", size: 1) { $0[0] == 1 || $0[0] == 2 }
        case 7 where !loose && index > 0: return Wanted(word: "W:2", size: 2, isNumber: false, isGap: true) { _ in true }
        default:
            let open = before.indices.filter { before[$0].isNumber }
            guard let other = open.randomElement(using: &dice) else { return Wanted(word: "1:\(number)", size: 1) { $0 == [number] } }
            let root = before[other].root ?? other
            // Only one may come again where there is room.
            if let used = before.compactMap(\.root).first, used != root { return Wanted(word: "1:\(number)", size: 1) { $0 == [number] } }
            return Wanted(word: "\(before[other].size):=\(other + 1)", size: before[other].size, root: root, fits: before[root].fits)
        }
    }

    /// Tries every way, the lowest places first. Nil: there is none.
    private func slow(_ values: [Wanted], _ order: ScanTogether.Order, _ bytes: [UInt8], from start: Int, stretch: Int) -> [Int]? {
        let end = min(start + stretch, bytes.count)
        var places: [Int] = []
        func isGood(_ index: Int, _ at: Int) -> Bool {
            let value = values[index], range = at..<at + value.size
            guard range.upperBound <= end, value.fits(Array(bytes[range])) else { return false }
            if let root = value.root, bytes[range] != bytes[places[root]..<places[root] + value.size] { return false }
            if order == .fitting, value.isNumber, at % value.size != 0 { return false }
            return zip(places, values).allSatisfy { $0 + $1.size <= at || at + value.size <= $0 }
        }
        func place(_ index: Int) -> Bool {
            if index == values.count { return places.min() == start }
            let from = order == .given ? places.last.map { $0 + values[index - 1].size } ?? start : start
            for at in from..<max(from, end) where (index > 0 || order != .given || at == start) && isGood(index, at) {
                places.append(at)
                if place(index + 1) { return true }
                places.removeLast()
            }
            return false
        }
        return place(0) ? places : nil
    }

    func testSeveralValuesAreFoundAsASlowSearchFindsThem() throws {
        var dice = Dice(state: 5), counts: [ScanTogether.Order: Int] = [:], withAgain = 0
        for round in 0..<240 {
            let order = ScanTogether.Order.allCases[round % 3], step = [1, 1, 2, 4, 3][round % 5]
            let isTight = order == .given && round % 2 == 0
            var values: [Wanted] = []
            for index in 0..<Int.random(in: 1...(order == .given ? 5 : 3), using: &dice) { values.append(value(&dice, index, values, loose: order != .given)) }
            if values.allSatisfy({ $0.word == "1:*" || $0.isGap }) { values.append(Wanted(word: "1:1", size: 1) { $0 == [1] }) }
            let sum = values.reduce(0) { $0 + $1.size }, stretch = isTight ? sum : sum + Int.random(in: 0...6, using: &dice)
            let bytes = (0..<330).map { _ in [0, 0, 1, 2, 3, 0x11].randomElement(using: &dice)! as UInt8 }
            let line = (["BA:\(step)"] + (isTight ? [] : ["BS:\(stretch)"]) + (order == .given ? [] : [order == .fitting ? "OOO:A" : "OOO:U"]) + values.map(\.word)).joined(separator: " ")
            let session = session(bytes)
            XCTAssertEqual(try first(session, ScanRule(.exact, searchLine: line)), .done, line)
            let wanted = bytes.indices.filter { (Int(Self.start) + $0) % step == 0 }.compactMap { slow(values, order, bytes, from: $0, stretch: stretch) }
            let found = try hits(session, bytes)
            func shown(_ list: [Int]) -> [Int] { zip(list, values).filter { !$0.1.isGap }.map(\.0) }
            if order == .given {
                XCTAssertEqual(found, wanted.map(shown), line)
            } else {
                XCTAssertEqual(found.map { $0.min() }, wanted.map { $0.min() }, line)
                for one in found {
                    let ranges = zip(one, values).map { $0..<$0 + $1.size }.sorted { $0.lowerBound < $1.lowerBound }
                    XCTAssertTrue(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound }, "one over another: \(line)")
                    XCTAssertTrue((ranges.last?.upperBound ?? 0) - (one.min() ?? 0) <= stretch, line)
                    for (index, at) in one.enumerated() {
                        let here = Array(bytes[at..<at + values[index].size])
                        XCTAssertTrue(values[index].fits(here) && (order == .any || !values[index].isNumber || at % values[index].size == 0), line)
                        if let root = values[index].root { XCTAssertEqual(here, Array(bytes[one[root]..<one[root] + here.count]), line) }
                    }
                }
            }
            counts[order, default: 0] += found.count
            if values.contains(where: { $0.root != nil }), !found.isEmpty { withAgain += 1 }
        }
        XCTAssertTrue(ScanTogether.Order.allCases.allSatisfy { counts[$0, default: 0] > 50 }, "\(counts)")
        XCTAssertGreaterThan(withAgain, 20)
    }

    /// Each of these once: over a border of two pieces, twice the same, just inside and just outside of the stretch.
    func testBordersTheSameTwiceAndTheStretch() throws {
        func found(_ line: String, _ put: [(Int, [UInt8])]) throws -> [[Int]] {
            var bytes = [UInt8](repeating: 0, count: 256)
            for (at, some) in put { bytes.replaceSubrange(at..<at + some.count, with: some) }
            let session = session(bytes)
            XCTAssertEqual(try first(session, ScanRule(.exact, searchLine: line)), .done, line)
            return try hits(session, bytes)
        }
        let seven: [UInt8] = [7, 0, 0, 0], nine: [UInt8] = [9, 0, 0, 0]
        XCTAssertEqual(try found("4:7 4:9", [(60, seven), (64, nine)]), [[60, 64]])
        XCTAssertEqual(try found("BA:1 4:7 4:9", [(62, seven), (66, nine)]), [[62, 66]])
        XCTAssertEqual(try found("BS:24 OOO:A 4:7 4:9", [(76, seven), (56, nine)]), [[76, 56]])
        XCTAssertEqual(try found("BS:23 OOO:A 4:7 4:9", [(76, seven), (56, nine)]), [], "one byte over the stretch")
        XCTAssertEqual(try found("BS:24 4:7 4:9", [(76, seven), (56, nine)]), [], "not in this order")
        XCTAssertEqual(try found("BS:24 4:9 4:7", [(76, seven), (56, nine)]), [[56, 76]])
        XCTAssertEqual(try found("BS:23 4:9 4:7", [(76, seven), (56, nine)]), [])
        XCTAssertEqual(try found("BS:16 OOO:A 4:7 4:7", [(60, seven)]), [], "there is one only")
        XCTAssertEqual(try found("BS:16 OOO:A 4:7 4:7", [(60, seven), (68, seven)]), [[60, 68]])
        XCTAssertEqual(try found("BS:16 OOO:A 4:7 4:9", [(61, seven), (68, nine)]), [], "not at a multiple of 4")
        XCTAssertEqual(try found("BA:1 BS:16 OOO:U 4:7 4:9", [(61, seven), (68, nine)]), [[61, 68]])
        // The end of the memory.
        XCTAssertEqual(try found("4:7 4:9", [(248, seven), (252, nine)]), [[248, 252]])
        XCTAssertEqual(try found("4:7 4:9", [(252, seven)]), [])
        // Texts, bytes, decimals and signs.
        XCTAssertEqual(try found("BA:1 BS:40 S:'ABC' SUX:'Zo' F:1.5 B:'4? 05'", [(50, Array("abc".utf8)), (60, [0x5A, 0, 0x6F, 0]), (66, [0, 0, 0xC0, 0x3F]), (72, [0x4C, 5])]),
                       [[50, 60, 66, 72]])
        XCTAssertEqual(try found("BA:1 SX:'ABC' 1:1", [(50, Array("abc".utf8) + [1])]), [])
        XCTAssertEqual(try found("1:200 1:-56", [(64, [200, 200])]), [[64, 65]], "with a sign or without")
        XCTAssertEqual(try found("2R:-5--1 2:7", [(64, [0xFB, 0xFF, 7, 0]), (72, [0xFA, 0xFF, 7, 0]), (80, [0, 0, 7, 0])]), [[64, 66]])
        // Unknown numbers that come again: 5 has to be passed over.
        XCTAssertEqual(try found("BS:16 4:7 4R:1-6 4:=2", [(64, seven), (68, [5, 0, 0, 0]), (72, [6, 0, 0, 0]), (76, [6, 0, 0, 0])]), [[64, 72, 76]])
    }

    // MARK: Next

    func testANextSearchLooksWhereEachValueWas() throws {
        var bytes = [UInt8](repeating: 0, count: 300)
        // Three times 7 and 9, 8 bytes apart.
        for at in [20, 120, 220] { (bytes[at], bytes[at + 8]) = (7, 9) }
        let target = FakeTarget([(Self.start, bytes)]), session = ScanSession(memory: target, settings: settings())
        XCTAssertEqual(try first(session, ScanRule(.exact, searchLine: "BS:16 4:7 4:9")), .done)
        XCTAssertEqual(try hits(session, bytes), [[20, 28], [120, 128], [220, 228]])
        // At the first one 10 stands nearer now, and where 9 was is 11.
        (bytes[24], bytes[28], bytes[128]) = (10, 11, 10)
        bytes[132] = 50   // between nothing: no value
        target.replace([(Self.start, bytes)])
        XCTAssertEqual(try next(session, ScanRule(.exact, searchLine: "BS:16 4:7 4:10")), .done)
        XCTAssertEqual(try hits(session, bytes), [[120, 128]], "the same values: looked at where they were")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchLine: "BS:16 4:7 2:10")), .done)
        XCTAssertEqual(try hits(session, bytes), [[20, 24], [120, 128]], "other values: looked for anew from there")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.changed, searchLine: "")), .done)
        XCTAssertEqual(try hits(session, bytes), [[20, 28], [120, 128]])
        XCTAssertEqual(session.result?.together?.line, "BA:4 BS:16 4:7 4:9")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.same, searchLine: "")), .done)
        XCTAssertEqual(try hits(session, bytes), [[220, 228]], "the 50 is none of the values")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchLine: "BS:16 4:7 4:10", isNot: true)), .done)
        XCTAssertEqual(try hits(session, bytes), [[20, 28], [220, 228]])
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchLine: "BS:8 4:7 4R:9-11")), .done)
        XCTAssertEqual(session.result?.count, 0, "they lie wider than the new stretch")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchLine: "BS:16 OOO:A 4:7 4:=1")), .done)
        XCTAssertEqual(session.result?.count, 0)
    }

    func testAValueThatCannotBeReadDropsTheHit() throws {
        let page = UInt64(FakeTarget.page), at = Self.start + page - 4
        let target = FakeTarget(pages: 2), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        for place in [at, at + 40] {
            target.put(UInt32(7), at: place)
            target.put(UInt32(9), at: place + 8)
        }
        XCTAssertEqual(try first(session, ScanRule(.exact, searchLine: "BS:12 4:7 4:9")), .done)
        XCTAssertEqual(session.result?.count, 2)
        target.spoil(page: Self.start + page)
        XCTAssertEqual(try next(session, ScanRule(.same, searchLine: "")), .done)
        XCTAssertEqual([session.result?.count, session.result?.droppedCount], [0, 2])
        let again = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(again, ScanRule(.exact, searchLine: "BS:12 4:7 4R:0-9")), .done)
        XCTAssertEqual(again.result?.count, 0, "zeros that were never read are no value")
    }

    // MARK: The line

    func testTheLineComesBackAsItWas() throws {
        let rows: [(typed: String, line: String)] = [
            ("BA:8 4:100 4R:0-500 W:8 FP:1.5", "BA:8 BS:20 4:100 4R:0-500 W:8 FP:1.5"),
            ("bs:64 ooo:a 4:12 4:7 f:80", "BA:4 BS:64 OOO:A 4:12 4:7 F:80"),
            ("  4:0x1F\t2: OOO:U BS:32 ", "BA:4 BS:32 OOO:U 4:31 2:*"),
            ("4:5+3 8:18446744073709551615 1:-128", "BA:4 BS:13 4:8 8:18446744073709551615 1:-128"),
            ("DR:-1.50--1e-3 D:1e3 D:12.50", "BA:4 BS:24 DR:-1.50--0.001 D:1e3 D:12.50"),
            ("4R:9-2 2R:-1-0x1f", "BA:4 BS:6 4R:2-9 2R:-1-31"),
            ("F:1e-45 DR:1e-300-2e-300", "BA:4 BS:12 F:1e-45 DR:1e-300-2e-300"),
            ("SX:'it''s BS:9 4:1' SUP:'\u{301}e' 1:*", "BA:4 BS:18 SX:'it''s BS:9 4:1' SUP:'\u{301}e' 1:*"),
            ("b:488b??05*4? BP:'?1'", "BA:4 BS:7 B:'48 8B ?? 05 ?? 4?' BP:'?1'"),
            ("4P:* 4RP:1-2 4PR:1-2 4:=1 4:=4", "BA:4 BS:20 4P:* 4RP:1-2 4RP:1-2 4:=1 4:=4"),
        ]
        for (typed, line) in rows {
            let one = try ScanTogether(line: typed)
            XCTAssertEqual(Array(one.line.unicodeScalars), Array(line.unicodeScalars))
            XCTAssertEqual(try ScanTogether(line: one.line), one, typed)
            XCTAssertEqual(try ScanTogether(one.values, order: one.order, stretch: one.stretch, step: one.step), one, typed)
        }
    }

    func testAnyLineThatCanBeMadeCanBeReadBack() throws {
        var dice = Dice(state: 6), made = 0
        let letters = Array("aZ '\u{301}:é漢=*\\\"0".unicodeScalars)
        for _ in 0..<2000 {
            var values: [ScanTogether.Value] = []
            for index in 0..<Int.random(in: 1...6, using: &dice) {
                let kind = ScanTogether.Kind.allCases.randomElement(using: &dice)!
                func number() -> String {
                    guard kind == .float || kind == .double else { return "\(Int.random(in: -128...127, using: &dice))" }
                    return "\(Int.random(in: -999...999, using: &dice))e\(Int.random(in: -44...30, using: &dice))"
                }
                let what: ScanTogether.What = switch Int.random(in: 0..<7, using: &dice) {
                case 0: .number(kind, number())
                case 1: .range(kind, number(), number())
                case 2: .any(kind)
                case 3: index > 0 ? .same(kind, as: Int.random(in: 0..<index, using: &dice)) : .any(kind)
                case 4: .gap(Int.random(in: 1...9, using: &dice))
                case 5: .bytes("4? \(Int.random(in: 10...99, using: &dice))")
                default:
                    .text(String(String.UnicodeScalarView((0..<Int.random(in: 1...9, using: &dice)).map { _ in letters.randomElement(using: &dice)! })),
                          TextForm.allCases.randomElement(using: &dice)!, ignoresCase: Bool.random(using: &dice))
                }
                values.append(ScanTogether.Value(what, isPicked: Bool.random(using: &dice)))
            }
            // Some do not go together: "the same" as a text, a gap in any order.
            guard let one = try? ScanTogether(values, order: ScanTogether.Order.allCases.randomElement(using: &dice)!, stretch: Bool.random(using: &dice) ? 200 : nil,
                                              step: Int.random(in: 1...4096, using: &dice)) else { continue }
            made += 1
            let back = try ScanTogether(line: one.line)
            XCTAssertEqual(back, one, one.line)
            XCTAssertEqual(Array(back.line.unicodeScalars), Array(one.line.unicodeScalars))
        }
        XCTAssertGreaterThan(made, 200)
    }

    func testEveryLimitAndEveryFault() {
        func fault(_ line: String) -> TogetherFault? {
            do throws(TogetherFault) { _ = try ScanTogether(line: line); return nil } catch { return error }
        }
        func ones(_ count: Int) -> String { Array(repeating: "1:1", count: count).joined(separator: " ") }
        let rows: [(String, TogetherFault?)] = [
            (ones(16), nil), (ones(17), TogetherFault(.tooManyValues(limit: 16), at: 17)),
            ("BS:64 OOO:A " + ones(8), nil), ("BS:64 OOO:A " + ones(9), TogetherFault(.tooManyValues(limit: 8))),
            ("BS:1024 1:1", nil), ("BS:1025 1:1", TogetherFault(.stretchTooLong(limit: 1024))),
            ("W:1023 1:1", nil), ("W:1024 1:1", TogetherFault(.stretchTooLong(limit: 1024))), ("1:1 W:1025", TogetherFault(.badGap(limit: 1024), at: 2)),
            ("1:1 W:0", TogetherFault(.badGap(limit: 1024), at: 2)),
            ("BS:256 1:* 1:=1", nil), ("BS:257 1:* 1:=1", TogetherFault(.stretchTooLong(limit: 256))), ("W:300 1:* 1:=2", nil),
            ("BS:9 1:* 2:* 1:=1 2:=2", TogetherFault(.severalAgain)), ("BS:6 1:* 2:* 1:=1 2:=2", nil),
            ("BA:4096 1:1", nil), ("BA:4097 1:1", TogetherFault(.badStep(limit: 4096))), ("BA:0 1:1", TogetherFault(.badStep(limit: 4096))),
            ("1:1 BA:x", TogetherFault(.badStep(limit: 4096), at: 2)), ("1:1 BS:99999999999999999999", TogetherFault(.stretchTooLong(limit: 1024), at: 2)),
            ("SX:'" + String(repeating: "a", count: 256) + "'", nil), ("SX:'" + String(repeating: "a", count: 257) + "'", TogetherFault(.pattern(.tooLong(limit: 256)), at: 1)),
            ("1:1" + String(repeating: " ", count: 1021), nil), ("1:1" + String(repeating: " ", count: 1022), TogetherFault(.tooLong(limit: 1024))),
            // Read, but no line of it could be read back: each quote is typed twice.
            ("SX:'" + String(repeating: "''", count: 240) + "' SX:'" + String(repeating: "''", count: 240) + "' W:1 W:1 W:1 W:1 W:1", nil),
            ("SX:'" + String(repeating: "''", count: 250) + "' SX:'" + String(repeating: "''", count: 251) + "'", TogetherFault(.tooLong(limit: 1024))),
            ("", TogetherFault(.empty)), ("BA:4", TogetherFault(.empty)), ("4", TogetherFault(.unknownWord, at: 1)), ("1:1 3:1", TogetherFault(.unknownWord, at: 2)),
            ("P:1", TogetherFault(.unknownWord, at: 1)), ("SR:'a'", TogetherFault(.unknownWord, at: 1)), ("S:a", TogetherFault(.unknownWord, at: 1)),
            ("S:'a'b", TogetherFault(.unknownWord, at: 1)), ("1:1 OOO:B BS:4", TogetherFault(.unknownWord, at: 2)),
            ("BA:4 BA:4 1:1", TogetherFault(.twice, at: 2)), ("BS:4 1:1 BS:4", TogetherFault(.twice, at: 3)), ("OOO:A OOO:U 1:1", TogetherFault(.twice, at: 2)),
            ("1:1 S:'a''", TogetherFault(.unfinished, at: 2)), ("4R:5 1:1", TogetherFault(.notRange, at: 1)), ("4R:* 1:1", TogetherFault(.notRange, at: 1)),
            ("4R:-", TogetherFault(.notRange, at: 1)), ("1:1 1:256", TogetherFault(.number(.tooLarge), at: 2)), ("4:1.5", TogetherFault(.number(.notWhole), at: 1)),
            ("1R:-1-200", TogetherFault(.number(.tooLarge), at: 1)), ("B:'4'", TogetherFault(.pattern(.halfByte(at: 1)), at: 1)),
            ("SX:'a\nb'", TogetherFault(.newLine, at: 1)), ("1:1 1:=2", TogetherFault(.nothingBefore, at: 2)), ("1:1 2:=1", TogetherFault(.nothingBefore, at: 2)),
            ("1:=1", TogetherFault(.nothingBefore, at: 1)), ("1:1 1:=0", TogetherFault(.nothingBefore, at: 2)), ("S:'a' 1:=1", TogetherFault(.nothingBefore, at: 2)),
            ("OOO:A BS:9 1:1 W:1", TogetherFault(.gapInAnyOrder, at: 4)), ("OOO:A 1:1", TogetherFault(.needsStretch)),
            ("BS:4 4:1 1:1", TogetherFault(.stretchTooShort(needs: 5))), ("1:* W:4 8:", TogetherFault(.onlyAnything)),
        ]
        for (line, wanted) in rows { XCTAssertEqual(fault(line).map { "\($0.reason) \($0.at ?? 0)" }, wanted.map { "\($0.reason) \($0.at ?? 0)" }, line) }
    }

    // MARK: Limits of a search

    func testAListAsksForRoomBeforeItGrows() throws {
        var settings = settings()
        settings.limits.memory = 100_000
        let rule = try ScanRule(.exact, searchLine: "BA:1 1:0 1:0")
        let work = ScanWork(rule: rule, step: 1, base: nil, memory: FakeTarget(pages: 1), settings: settings)
        XCTAssertEqual(try work.grow(10), 65_536)
        XCTAssertEqual(try work.grow(10), 100_000 - 65_536)
        XCTAssertThrowsError(try work.grow(1)) { XCTAssertEqual($0 as? ScanStop, .memory(limit: 100_000)) }
        work.shrink(65_536)
        XCTAssertEqual(try work.grow(65_536), 65_536)
        let session = ScanSession(memory: FakeTarget(pages: 1), settings: settings)
        XCTAssertEqual(try first(session, rule), .stopped(.memory(limit: 100_000)))
        XCTAssertNil(session.result)
    }

    /// The piece that is looked at when stop is pressed is not finished.
    func testStopIsHeardInTheMiddleOfAPiece() throws {
        let target = FakeTarget(pages: 4), held = Shared<ScanWork?>(nil)
        target.onRead = { _ in held.value?.stop(.cancelled) }
        for line in ["BA:1 1:0 1:0", "BS:200 OOO:U 1:0 1:*"] {
            let work = ScanWork(rule: try ScanRule(.exact, searchLine: line), step: 1, base: nil, memory: target, settings: scanSettings(tempDir()))
            held.value = work
            XCTAssertNil(work.run())
            XCTAssertEqual(work.stopped, .cancelled)
            XCTAssertEqual(work.progress.done, 0, line)
        }
        held.value = nil
    }

    // MARK: Over the wire

    func testTheQuestionsGoOutAsTyped() throws {
        let bulgarian = Locale(identifier: "bg_BG")
        var fields = ScanFields()
        func sent(_ rule: ScanRule, _ typed: String) throws -> LabRule {
            fields.value = typed
            guard case .scanNext(let sent, _, _, _) = try LabCall.of(.next(MemorySearch(rule, step: nil, area: ScanArea(), fields: fields, locale: bulgarian))) else { throw CancellationError() }
            return sent
        }
        XCTAssertEqual(try sent(ScanRule(.exact, allNumbers: "12,5", rounding: .near, locale: bulgarian), "12,5"),
                       LabRule(.exact, allNumbers: "12.5", rounding: .near, locale: MemorySearch.locale))
        XCTAssertEqual(try sent(ScanRule(.exact, searchBits: "1?0", isNot: true), "1?0"), LabRule(.exact, searchBits: "1?0", isNot: true))
        XCTAssertEqual(try sent(ScanRule(.exact, searchLine: "S:'a,b' F:1.5"), "S:'a,b' F:1.5"), LabRule(.exact, searchLine: "S:'a,b' F:1.5"))
    }
}
