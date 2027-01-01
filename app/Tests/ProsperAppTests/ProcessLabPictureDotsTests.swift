import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3502: bytes to dots, the place of a dot, and what is read.
final class ProcessLabPictureDotsTests: XCTestCase {
    private func dot(_ kind: ProcessLabPictureKind, _ bytes: [UInt8], ignoresAlpha: Bool = true, low: Double = 0, high: Double = 1) -> [UInt32] {
        let look = ProcessLabPictureLook(kind: kind, ignoresAlpha: ignoresAlpha, low: low, high: high), four = bytes + [UInt8](repeating: 0, count: 4 - bytes.count)
        let pixel = look.pixel(four[0], four[1], four[2], four[3])
        return [pixel & 255, pixel >> 8 & 255, pixel >> 16 & 255, pixel >> 24]
    }
    private func layout(_ count: UInt64, from start: UInt64 = 0x1000, origin: UInt64? = nil, size: Int = 1, row: Int = 4) -> ProcessLabPictureLayout {
        ProcessLabPictureLayout(span: start...start + count - 1, origin: origin ?? start, size: size, row: row)
    }
    private func read(_ plan: ProcessLabPicturePlan, holes: Set<Int> = [], _ byte: (UInt64) -> UInt8 = { UInt8($0 & 255) }) -> ProcessLabPictureBytes {
        ProcessLabPictureBytes(plan, plan.pieces.enumerated().map { number, piece in
            holes.contains(number) ? nil : (0..<UInt64(piece.spot.count)).map { byte(piece.spot.address + $0) }
        })
    }

    // MARK: bytes to dots

    func testEachOrderPutsEachColourInItsPlace() {
        let bytes: [UInt8] = [10, 20, 30, 40]
        XCTAssertEqual(dot(.rgba, bytes), [10, 20, 30, 255])
        XCTAssertEqual(dot(.bgra, bytes), [30, 20, 10, 255])
        XCTAssertEqual(dot(.argb, bytes), [20, 30, 40, 255])
        XCTAssertEqual(dot(.abgr, bytes), [40, 30, 20, 255])
        XCTAssertEqual(ProcessLabPictureLook(kind: .bgra).words(bytes), "R 30  G 20  B 10  A 40")
        XCTAssertEqual(ProcessLabPictureLook(kind: .argb).words(bytes), "R 20  G 30  B 40  A 10")
    }

    func testTheOtherKinds() {
        XCTAssertEqual(dot(.grey, [77]), [77, 77, 77, 255])
        XCTAssertEqual(dot(.rgb565, [0x00, 0xF8]), [255, 0, 0, 255])
        XCTAssertEqual(dot(.rgb565, [0xE0, 0x07]), [0, 255, 0, 255])
        XCTAssertEqual(dot(.rgb565, [0x1F, 0x00]), [0, 0, 255, 255])
        XCTAssertEqual(dot(.rgb10, [0xFF, 0x03, 0, 0]), [255, 0, 0, 255])
        XCTAssertEqual(dot(.rgb10, [0, 0xFC, 0x0F, 0]), [0, 255, 0, 255])
        XCTAssertEqual(dot(.rgb10, [0, 0, 0xF0, 0x3F]), [0, 0, 255, 255])
        XCTAssertEqual(ProcessLabPictureLook(kind: .rgb10).words([0xFF, 0x03, 0, 0xC0]), "R 1023  G 0  B 0  A 3")
        XCTAssertEqual(ProcessLabPictureLook(kind: .grey).words([77]), "77")
        XCTAssertEqual(ProcessLabPictureLook(kind: .rgb565).words([0xE0, 0x07]), "R 0  G 63  B 0")
    }

    func testADecimalIsGreyBetweenItsEnds() {
        func bytes(_ value: Float) -> [UInt8] { withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } }
        XCTAssertEqual(dot(.decimal, bytes(0.5)).first, 127)
        XCTAssertEqual(dot(.decimal, bytes(-3)).first, 0)
        XCTAssertEqual(dot(.decimal, bytes(7)).first, 255)
        XCTAssertEqual(dot(.decimal, bytes(7), low: 0, high: 14).first, 127)
        XCTAssertEqual(dot(.decimal, bytes(.nan)).first, 0)
        XCTAssertEqual(dot(.decimal, bytes(.infinity)).first, 255)
        XCTAssertEqual(dot(.decimal, bytes(2), low: 2, high: 2).first, 255, "no division by nothing")
        XCTAssertEqual(ProcessLabPictureLook(kind: .decimal).words(bytes(0.5)), "0.5")
    }

    func testTransparencyCountsOnlyWhenAsked() {
        XCTAssertEqual(dot(.rgba, [255, 0, 0, 0]), [255, 0, 0, 255])
        XCTAssertEqual(dot(.rgba, [255, 0, 0, 0], ignoresAlpha: false), [128, 128, 128, 255])
        XCTAssertEqual(dot(.rgba, [255, 0, 0, 255], ignoresAlpha: false), [255, 0, 0, 255])
        XCTAssertEqual(dot(.argb, [0, 255, 0, 0], ignoresAlpha: false), [128, 128, 128, 255])
    }

    // MARK: the place of a dot

    func testARowLengthThatDoesNotDivideTheRegion() {
        let all = layout(10)
        XCTAssertEqual(all.rows, 3)
        XCTAssertEqual(all.address(row: 1, column: 3), 0x1007)
        XCTAssertEqual(all.address(row: 2, column: 1), 0x1009)
        XCTAssertNil(all.address(row: 2, column: 2), "behind the last byte")
        XCTAssertNil(all.address(row: 3, column: 0))
        XCTAssertNil(all.address(row: 0, column: 4))
        let pixels = read(ProcessLabPicturePlan(all, top: 0, seen: 3, isAround: false)).pixels(ProcessLabPictureLook(kind: .grey))
        XCTAssertEqual(pixels.count, 12)
        XCTAssertEqual(pixels.map { $0 == 0 }, [Bool](repeating: false, count: 10) + [true, true], "what lies behind the region is no dot")
    }

    func testAPictureThatStartsInTheMiddleOfARegion() {
        let all = layout(10, origin: 0x1002)
        XCTAssertEqual(all.lead, 2)
        XCTAssertEqual(all.rows, 3)
        XCTAssertNil(all.address(row: 0, column: 1), "before the first byte")
        XCTAssertEqual(all.address(row: 0, column: 2), 0x1000)
        XCTAssertEqual(all.address(row: 1, column: 0), 0x1002)
        XCTAssertEqual(all.row(of: 0x1002), 1)
        XCTAssertEqual(all.start(ofRow: 0), 0x1000)
        let wide = layout(0x100, origin: 0x1008, size: 4, row: 16)
        XCTAssertEqual(wide.address(row: 1, column: 3), 0x1014)
        XCTAssertEqual(ProcessLabPictureLayout.fitted(1), 4)
        XCTAssertEqual(ProcessLabPictureLayout.fitted(9_999), 4_096)
    }

    func testTheEndOfTheAddressSpace() {
        let all = ProcessLabPictureLayout(span: UInt64.max - 9...UInt64.max, origin: .max - 9, size: 4, row: 4)
        let plan = ProcessLabPicturePlan(all, top: 0, seen: 100, isAround: true)
        XCTAssertEqual(plan.pieces.map(\.spot), [MemorySpot(address: .max - 9, count: 10)])
        XCTAssertEqual(ProcessLabPictureLayout(span: 0...UInt64.max, origin: 0, size: 1, row: 4).rows > 0, true)
    }

    func testZoomGoesByWholeSteps() {
        XCTAssertEqual(ProcessLabPictureLayout.zoom(1, by: 1), 2)
        XCTAssertEqual(ProcessLabPictureLayout.zoom(1, by: -1), 1)
        XCTAssertEqual(ProcessLabPictureLayout.zoom(6, by: 1), 8)
        XCTAssertEqual(ProcessLabPictureLayout.zoom(32, by: 1), 32)
    }

    // MARK: what is read

    func testOnlyWhatIsSeenAndAScreenAroundItIsRead() {
        let all = layout(0x10_0000, size: 4, row: 64)      // 256 bytes a row, 4,096 rows
        XCTAssertEqual(ProcessLabPicturePlan(all, top: 1_000, seen: 50, isAround: true).rows, 950..<1_100)
        XCTAssertEqual(ProcessLabPicturePlan(all, top: 1_000, seen: 50, isAround: false).rows, 1_000..<1_050)
        XCTAssertEqual(ProcessLabPicturePlan(all, top: 4_090, seen: 50, isAround: true).rows, 4_040..<4_096)
        let plan = ProcessLabPicturePlan(all, top: 15, seen: 2, isAround: false)
        XCTAssertEqual(plan.pieces.map(\.spot), [MemorySpot(address: 0x1F00, count: 256), MemorySpot(address: 0x2000, count: 256)], "cut where a page ends")
    }

    func testAPictureNeverNeedsMoreThanFourMegabytes() {
        let all = layout(64 << 20, size: 4, row: 4_096)
        for top in [0, 1, 7, 2_000] {
            let plan = ProcessLabPicturePlan(all, top: top, seen: 1_400, isAround: true)
            XCTAssertLessThanOrEqual(plan.pieces.reduce(0) { $0 + $1.spot.count }, 4 << 20)
            XCTAssertEqual(plan.step, 6)
            XCTAssertEqual(plan.rows.lowerBound % plan.step, 0, "the same rows while one scrolls")
            XCTAssertGreaterThanOrEqual(plan.rows.upperBound, top + 1_400)
        }
        let bytes = read(ProcessLabPicturePlan(all, top: 6, seen: 1_400, isAround: false)) { UInt8(($0 - 0x1000) / 16_384 & 255) }
        XCTAssertEqual(bytes.dot(row: 12, column: 0), .value([12, 12, 12, 12]))
        XCTAssertEqual(bytes.dot(row: 14, column: 0), .value([12, 12, 12, 12]), "the row above stands for it")
        XCTAssertEqual(bytes.shown(row: 14), 12)
        XCTAssertEqual(ProcessLabPicturePlan(all, top: 0, seen: 200, isAround: true).step, 1)
    }

    func testAHoleIsNoZero() {
        let plan = ProcessLabPicturePlan(layout(0x3000, row: 0x800), top: 0, seen: 6, isAround: false)
        XCTAssertEqual(plan.pieces.count, 3)
        let bytes = read(plan, holes: [1]), pixels = bytes.pixels(ProcessLabPictureLook(kind: .grey))
        XCTAssertEqual(bytes.holes, [0x1000..<0x2000])
        XCTAssertEqual(pixels[0x1000], 0, "no colour, so that the pattern is seen")
        XCTAssertEqual(pixels[0x1FFF], 0)
        XCTAssertEqual(pixels[0x2000], 255 << 24, "a zero that was read is black")
        XCTAssertEqual(bytes.dot(row: 2, column: 0), .hole)
        XCTAssertEqual(bytes.dot(row: 4, column: 5), .value([5]))
        XCTAssertEqual(bytes.dot(row: 6, column: 0), .late)
        XCTAssertEqual(ProcessLabPictureBytes(plan, []).holes, [0..<0x3000], "what an answer left out is a hole")
    }

    func testALaterReadingChangesOnlyItsRows() {
        let all = layout(0x4000, row: 0x1000), whole = read(ProcessLabPicturePlan(all, top: 0, seen: 4, isAround: false), holes: [0, 1, 3])
        let part = ProcessLabPicturePlan(all, top: 1, seen: 2, isAround: false)
        let new = whole.renewed(by: read(part, holes: [1]) { _ in 9 })
        XCTAssertEqual(new.holes, [0..<0x1000, 0x2000..<0x4000])
        XCTAssertEqual(new.dot(row: 1, column: 0), .value([9]))
        XCTAssertTrue(whole.covers(part))
        XCTAssertFalse(read(part).covers(whole.plan))
        XCTAssertEqual(read(part).renewed(by: whole), read(part), "rows that are not there are not taken")
    }

    // MARK: the strip

    func testTheStripShowsTheNeighboursInTheirOrder() throws {
        let regions = ByteRegions((1...40).map { ByteFindTests.region(UInt64($0) * 0x10_0000, 0x4000) })
        let strip = ProcessLabPictureStrip(regions, current: 20, height: 340, scale: 1)
        XCTAssertEqual(strip.bands.map(\.index), Array(try XCTUnwrap(strip.bands.first).index...(try XCTUnwrap(strip.bands.last)).index))
        let own = try XCTUnwrap(strip.bands.first { $0.index == 20 })
        XCTAssertEqual(own.y + own.height / 2, 170, accuracy: 1, "in the middle")
        XCTAssertGreaterThanOrEqual(own.height, 34, "room for two lines")
        XCTAssertEqual(strip.address(at: own.y + 1, in: regions), 21 * 0x10_0000)
        XCTAssertEqual(strip.address(at: own.y + own.height / 2 + 1, in: regions), 21 * 0x10_0000 + 0x2000, "at the start of a page")
        XCTAssertNil(strip.address(at: -35, in: regions), "above the one that is cut off at the edge")
        XCTAssertEqual(ProcessLabPictureStrip(regions, current: 0, height: 340, scale: 1).bands.first, .init(index: 0, y: 0, height: 34))
        let end = try XCTUnwrap(ProcessLabPictureStrip(regions, current: 39, height: 340, scale: 1).bands.last)
        XCTAssertEqual(end.y + end.height, 340, accuracy: 0.01)
        XCTAssertEqual(ProcessLabPictureStrip(ByteRegions([]), current: 0, height: 340, scale: 1).bands, [])
        let memory = MemoryRegion(start: 0x1000, size: 0x1000)
        let mark = try XCTUnwrap(ProcessLabPictureStrip.mark(.init(index: 0, y: 100, height: 40), memory, 0x1800...0x1BFF, least: 4))
        XCTAssertEqual(mark.y, 120, accuracy: 0.01)
        XCTAssertEqual(mark.height, 10, accuracy: 0.01)
        XCTAssertNil(ProcessLabPictureStrip.mark(.init(index: 0, y: 100, height: 40), memory, 0x2000...0x2FFF, least: 4))
    }

    // MARK: the choices

    @MainActor
    func testTheChoicesAreOfOneProgram() {
        let all = ProcessLabPictureChoices()
        all["/a"] = ProcessLabPictureChoice(row: 99, kind: .grey, zoom: 4)
        XCTAssertEqual(all["/a"].row, 99)
        XCTAssertEqual(all["/b"], ProcessLabPictureChoice())
        for number in 0..<ProcessLabPictureChoices.most { all["/\(number)"] = ProcessLabPictureChoice(row: 5) }
        XCTAssertEqual(all["/a"], ProcessLabPictureChoice(), "the oldest one goes")
    }
}
