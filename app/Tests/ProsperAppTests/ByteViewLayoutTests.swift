import XCTest
@testable import ProcessMemoryCore

/// #3376: rows, columns, numbers and the selection of the byte view. No memory but made-up bytes.
final class ByteViewLayoutTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let whole: ClosedRange<UInt64> = 0...UInt64.max

    // MARK: Rows

    func testRowsBeginAtMultiplesAndTheFirstOneHasEmptyPlaces() {
        let layout = ByteLayout(span: 0x1003...0x1025, length: 16)
        XCTAssertEqual(layout.lastRow, 2)
        XCTAssertEqual(layout.row(0), ByteRow(range: 0x1003...0x100F, lead: 3))
        XCTAssertEqual(layout.row(1), ByteRow(range: 0x1010...0x101F, lead: 0))
        XCTAssertEqual(layout.row(2), ByteRow(range: 0x1020...0x1025, lead: 0))
        XCTAssertEqual(layout.row(9), layout.row(2), "no row behind the last one")
        XCTAssertEqual([0x1003, 0x100F, 0x1010, 0x1025, 0, UInt64.max].map(layout.row(of:)), [0, 0, 1, 2, 0, 2])
        XCTAssertEqual(layout.address(row: 0, place: 0), 0x1003)
        XCTAssertEqual(layout.address(row: 0, place: 3), 0x1003)
        XCTAssertEqual(layout.address(row: 2, place: 15), 0x1025)
    }

    /// Every row is exactly the bytes behind the one before it, at both ends of all addresses and with every length.
    func testNothingRunsOverAtTheEnds() {
        for length in ByteLayout.lengths {
            for span in [whole, 5...UInt64.max, (UInt64.max - 100)...UInt64.max, UInt64.max...UInt64.max, 0...0] {
                let layout = ByteLayout(span: span, length: length), last = layout.lastRow
                XCTAssertEqual(layout.row(0).range.lowerBound, span.lowerBound)
                XCTAssertEqual(layout.row(last).range.upperBound, span.upperBound)
                XCTAssertEqual(layout.row(.max), layout.row(last))
                for number in [last / 2, last - min(last, 1)] where number < last {
                    XCTAssertEqual(layout.row(number).range.upperBound + 1, layout.row(number + 1).range.lowerBound)
                }
                XCTAssertEqual(layout.row(of: span.upperBound), last)
                for way in ByteWay.allCases {
                    let layout = ByteLayout(span: span, way: way, length: length)
                    XCTAssertEqual(layout.number(at: span.upperBound).upperBound, span.upperBound)
                    XCTAssertEqual(layout.number(at: span.lowerBound).lowerBound, span.lowerBound)
                }
            }
        }
    }

    func testALengthIsAlwaysAMultipleOfEight() {
        XCTAssertEqual([Int.min, 0, 7, 8, 15, 16, 65, .max].map { ByteLayout(span: whole, length: $0).length }, [8, 8, 8, 8, 8, 16, 64, 64])
    }

    func testTheLongestRowThatFitsIsTaken() {
        for way in ByteWay.allCases {
            for length in ByteLayout.lengths {
                let needs = ByteLayout(span: whole, way: way, length: length).columns
                XCTAssertEqual(ByteLayout(span: whole, way: way, columns: needs).length, length)
                if length > 8 { XCTAssertLessThan(ByteLayout(span: whole, way: way, columns: needs - 1).length, length) }
            }
            XCTAssertEqual(ByteLayout(span: whole, way: way, columns: 0).length, 8)
        }
    }

    // MARK: Columns

    func testEveryNumberHasAColumnOfItsOwnAndAClickFindsIt() {
        for way in ByteWay.allCases {
            for length in ByteLayout.lengths {
                let layout = ByteLayout(span: whole, way: way, length: length)
                XCTAssertEqual(layout.digits, 16)
                var free = layout.digits + 1
                for index in 0..<layout.numbers {
                    let column = layout.column(number: index)
                    XCTAssertGreaterThanOrEqual(column, free, "\(way) \(length)")
                    for inside in [column, column + way.width - 1] { XCTAssertEqual(layout.place(atColumn: inside), index * way.size) }
                    free = column + way.width + 1
                }
                XCTAssertGreaterThanOrEqual(layout.column(text: 0), free)
                for place in 0..<length { XCTAssertEqual(layout.place(atColumn: layout.column(text: place)), place) }
                XCTAssertEqual(layout.place(atColumn: .min), 0)
                XCTAssertEqual(layout.place(atColumn: .max), length - 1)
            }
        }
        let bytes = ByteLayout(span: 0...0xFFFF)
        XCTAssertEqual(bytes.column(number: 8) - bytes.column(number: 7), 4, "a wider gap after eight bytes")
        XCTAssertEqual(bytes.column(number: 7) - bytes.column(number: 6), 3)
    }

    func testAnAddressHasEightDigitsOrAsManyAsTheLastOne() {
        XCTAssertEqual(ByteLayout(span: 0...0xFF).text(address: 0xAB), "000000AB")
        XCTAssertEqual(ByteLayout(span: 0...0x1_2345_6789).text(address: 0xAB), "0000000AB")
        XCTAssertEqual(ByteLayout(span: whole).text(address: .max), "FFFFFFFFFFFFFFFF")
    }

    // MARK: Numbers

    func testEachWayShowsItsNumber() {
        let seen = SeenBytes(start: 0x1000, bytes: [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0xC0, 0x3F, 0, 0, 0, 0])
        func text(_ way: ByteWay, _ index: Int = 0) -> String {
            let layout = ByteLayout(span: 0x1000...0x100F, way: way)
            return layout.text(index, of: layout.row(0), in: seen, locale: us)
        }
        XCTAssertEqual(ByteWay.allCases.map { text($0) }, ["FE", "FFFE", "FFFFFFFE", "FFFFFFFFFFFFFFFE", "-2", "-2", "-2", "-2",
                                                           "254", "65534", "4294967294", "18446744073709551614", "NaN 0xFFFFFFFE", "NaN 0xFFFFFFFFFFFFFFFE"])
        XCTAssertEqual(text(.float, 2), "1.5")
        XCTAssertEqual(text(.hex4, 2), "3FC00000")
        XCTAssertEqual(ByteWay.float.text([0, 0, 0xC0, 0x3F], locale: Locale(identifier: "de_DE")), "1,5")
    }

    func testNoTextIsWiderThanItsColumn() {
        var random = SystemRandomNumberGenerator()
        for way in ByteWay.allCases {
            let ends: [UInt64] = [0, .max, 1 << (way.size * 8 - 1), (1 << (way.size * 8 - 1)) - 1, UInt64(Float(-1.17549435e-38).bitPattern),
                                  (-Double.leastNormalMagnitude).bitPattern, UInt64(Float(-0.00012345679).bitPattern)]
            for bits in ends + (0..<3_000).map({ _ in UInt64.random(in: 0...(.max), using: &random) }) {
                let bytes = (0..<way.size).map { UInt8(truncatingIfNeeded: bits >> (8 * UInt64($0))) }
                let text = way.text(bytes, locale: us) ?? ""
                XCTAssertFalse(text.isEmpty)
                XCTAssertLessThanOrEqual(text.count, way.width, "\(way) \(text)")
            }
        }
        XCTAssertEqual(Set(ByteWay.allCases.map(\.title)).count, 14)
    }

    func testAByteThatCannotBeReadIsNeverAZero() {
        var bytes = [UInt8?](repeating: 0, count: 16)
        bytes[5] = nil
        let seen = SeenBytes(start: 0x1000, bytes: bytes)
        for way in ByteWay.allCases {
            let layout = ByteLayout(span: 0x1000...0x100F, way: way), row = layout.row(0)
            for index in 0..<layout.numbers {
                let text = layout.text(index, of: row, in: seen, locale: us), holds = (index * way.size..<(index + 1) * way.size).contains(5)
                XCTAssertEqual(text == "??", holds, "\(way) \(index) \(text)")
                XCTAssertEqual(layout.text(index, of: row, in: SeenBytes(start: 0, bytes: []), locale: us), "", "not read yet is no hole")
            }
        }
        // A number that the first address cuts, and none in front of it.
        let cut = ByteLayout(span: 0x1006...0x100F, way: .hex4)
        XCTAssertEqual((0..<4).map { cut.text($0, of: cut.row(0), in: seen, locale: us) }, ["", "??", "00000000", "00000000"])
    }

    // MARK: Selection

    /// Their selection ended at the first byte of the last value.
    func testAChosenNumberIsAllOfItsBytes() {
        for way in ByteWay.allCases {
            let layout = ByteLayout(span: 0x1000...0x1FFF, way: way), size = UInt64(way.size)
            XCTAssertEqual(ByteSelection(at: 0x1013, in: layout).count, size)
            let two = ByteSelection(at: 0x1010, in: layout).extended(to: 0x1020, in: layout)
            XCTAssertEqual(two.range, 0x1010...(0x1020 + size - 1))
            XCTAssertEqual(two.count, 0x10 + size)
            let back = ByteSelection(at: 0x1020, in: layout).extended(to: 0x1010, in: layout)
            XCTAssertEqual(back.range, two.range, "upwards it keeps the number where it began")
            XCTAssertEqual(back.extended(to: 0x1020, in: layout).count, size)
        }
        let bytes = ByteSelection(at: 0x1011, in: ByteLayout(span: 0x1000...0x1FFF)).extended(to: 0x1014, in: ByteLayout(span: 0x1000...0x1FFF))
        XCTAssertEqual(bytes.fitted(to: ByteLayout(span: 0x1000...0x1FFF, way: .signed4)).range, 0x1010...0x1017)
    }

    func testTheKeysMove() {
        let layout = ByteLayout(span: 0x1003...0x1041, way: .hex2), start = ByteSelection(at: 0x1024, in: layout)
        func to(_ move: ByteMove, from: ByteSelection? = nil) -> UInt64 { (from ?? start).moved(move, extending: false, in: layout).range.lowerBound }
        XCTAssertEqual([ByteMove.left, .right, .rowStart, .rowEnd, .first, .last, .rows(1), .rows(-1), .rows(-50), .rows(50), .rows(.min), .rows(.max)].map { to($0) },
                       [0x1022, 0x1026, 0x1020, 0x102E, 0x1003, 0x1040, 0x1034, 0x1014, 0x1004, 0x1040, 0x1004, 0x1040])
        let first = ByteSelection(at: 0, in: layout), last = ByteSelection(at: .max, in: layout)
        XCTAssertEqual([ByteMove.left, .rows(-1), .first].map { to($0, from: first) }, [0x1003, 0x1003, 0x1003])
        XCTAssertEqual([ByteMove.right, .rows(1), .last].map { to($0, from: last) }, [0x1040, 0x1040, 0x1040])
        XCTAssertEqual(start.moved(.rows(1), extending: true, in: layout).range, 0x1024...0x1035)
        XCTAssertEqual(start.moved(.left, extending: true, in: layout).range, 0x1022...0x1025)
    }

    func testAllAddressesCanBeChosenAndTheirNumberIsNoOverflow() {
        let all = ByteSelection(all: ByteLayout(span: whole, way: .hex8))
        XCTAssertEqual(all.range, whole)
        XCTAssertNil(all.count)
        let layout = ByteLayout(span: whole, way: .double), top = ByteSelection(at: .max, in: layout)
        XCTAssertEqual(top.range, (UInt64.max - 7)...UInt64.max)
        for move in [ByteMove.right, .rows(1), .rows(.max), .last, .rowEnd] { XCTAssertEqual(top.moved(move, extending: false, in: layout), top) }
    }

    // MARK: Scrolling

    func testTheScrollBarReachesBothEndsAndKeepsOrder() {
        for last: UInt64 in [1, 40, 1 << 43, (1 << 61) - 1] {
            XCTAssertEqual(ByteLayout.top(step: 0, last: last), 0)
            XCTAssertEqual(ByteLayout.top(step: ByteLayout.steps, last: last), last)
            XCTAssertEqual(ByteLayout.top(step: .max, last: last), last)
            XCTAssertEqual(ByteLayout.step(top: last, last: last), ByteLayout.steps)
            let half = ByteLayout.top(step: ByteLayout.steps / 2, last: last)
            XCTAssertEqual(half, last / 2)
        }
        XCTAssertEqual(ByteLayout.step(top: 5, last: 0), 0)
        XCTAssertEqual(ByteLayout.top(step: 5, last: 0), 0)
        XCTAssertEqual(ByteLayout.moved(5, by: .min, last: 9), 0)
        XCTAssertEqual(ByteLayout.moved(5, by: .max, last: 9), 9)
        XCTAssertEqual(ByteLayout.moved(5, by: -2, last: 9), 3)
    }

    /// #3387: both ways rounded down, so there and back ended one lower.
    func testAStepAndItsWayBackEndWhereTheyBegan() {
        let steps = ByteLayout.steps
        for last: UInt64 in [1, 40, 1_000_003, steps - 1, steps, steps + 1, 1 << 43, (1 << 61) - 1] {
            if last <= steps {
                for top in [0, 1, last / 3, last / 2, last - 1, last] { XCTAssertEqual(ByteLayout.top(step: ByteLayout.step(top: top, last: last), last: last), top, "row \(top) of \(last)") }
            }
            if last >= steps {
                for step in [0, 1, 2, 12_345, steps / 3, steps - 2, steps - 1, steps] { XCTAssertEqual(ByteLayout.step(top: ByteLayout.top(step: step, last: last), last: last), step, "step \(step) of \(last)") }
            }
        }
    }

    func testTheGapBetweenGroupsOfBytes() {
        for group in ByteLayout.groups {
            for length in ByteLayout.lengths {
                let layout = ByteLayout(span: whole, length: length, group: group)
                for place in 1..<length {
                    XCTAssertEqual(layout.column(number: place) - layout.column(number: place - 1), place % group == 0 ? 4 : 3, "\(group) \(place)")
                    XCTAssertEqual(layout.place(atColumn: layout.column(number: place)), place)
                }
                XCTAssertEqual(ByteLayout(span: whole, way: .hex1, columns: layout.columns, group: group).length, length)
                XCTAssertLessThan(ByteLayout(span: whole, way: .hex1, columns: layout.columns - 1, group: group).length, max(length, 9))
            }
        }
        XCTAssertEqual([Int.min, 0, 3, 16].map { ByteLayout(span: whole, group: $0).group }, [8, 8, 8, 8])
        for way in ByteWay.allCases where way != .hex1 { XCTAssertEqual(ByteLayout(span: whole, way: way, group: 2), ByteLayout(span: whole, way: way)) }
    }

    func testRowsCountFromAStart() {
        let layout = ByteLayout(span: 0x1000...0x1FFF, start: 0x1010)
        XCTAssertEqual([0x1000, 0x1010, 0x1020].map(layout.label(address:)), ["-00000010", "+00000000", "+00000010"])
        XCTAssertEqual([0x1000, 0x1010, 0x1020].map(layout.distance(to:)), ["10 before the start", "at the start", "10 after the start"])
        XCTAssertEqual(ByteLayout(span: 0x1000...0x1FFF).label(address: 0x1010), "00001010")
        XCTAssertNil(ByteLayout(span: 0x1000...0x1FFF).distance(to: 0x1010))
        XCTAssertEqual([0, UInt64.max].map { ByteLayout(span: 0x1000...0x1FFF, start: $0).start }, [0x1000, 0x1FFF])
        for (start, address, text) in [(UInt64.max, UInt64(0), "-FFFFFFFFFFFFFFFF"), (0, .max, "+FFFFFFFFFFFFFFFF")] {
            let layout = ByteLayout(span: whole, start: start)
            XCTAssertEqual(layout.label(address: address), text)
            XCTAssertEqual(layout.labelWidth, text.count)
            XCTAssertEqual(layout.column(number: 0), text.count + 2)
            XCTAssertEqual(ByteLayout(span: whole, way: .hex1, columns: layout.columns, start: start).length, 16)
        }
    }

    /// A step of one row is one row at the far end of 2^47 bytes too, where a Double of the bytes of all addresses is not exact.
    func testRowsStayExactFarAway() {
        for span in [0...(UInt64(1) << 47), whole] {
            let layout = ByteLayout(span: span, length: 24), last = layout.lastRow
            for back in 0..<100 {
                let row = ByteLayout.moved(last, by: -back - 1, last: last)
                XCTAssertEqual(row, last - UInt64(back) - 1)
                XCTAssertEqual(layout.row(row).range.lowerBound, (span.upperBound / 24 - UInt64(back) - 1) * 24)
            }
        }
    }
}
