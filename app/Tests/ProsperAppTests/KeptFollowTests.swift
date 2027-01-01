import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3488: the pointer rows of a made-up program are followed at each reading.
@MainActor
final class KeptFollowTests: XCTestCase {
    private typealias Rig = KeptTableRig

    nonisolated static func pointer(_ address: UInt64) -> [UInt8] { withUnsafeBytes(of: address.littleEndian) { Array($0) } }
    nonisolated static func row(_ name: String, _ place: KeptPlace, _ steps: [Int64], _ kind: ValueType = .uint8) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: place, kind: .number(kind), path: KeptPath(steps.map { PlaceDistance($0) })))
    }
    private func pointer(_ address: UInt64) -> [UInt8] { Self.pointer(address) }

    /// A table that is looked at, and all of its rows on screen.
    private func rig(_ rows: [KeptContent], _ values: [UInt64: [UInt8]], limits: KeptLimits = KeptLimits()) -> (Rig, [KeptID]) {
        let rig = Rig(KeptList(limits: limits)), ids = rig.model.add(rows)
        rig.source.values = values
        rig.model.onScreen = { ids }
        addTeardownBlock { @MainActor in rig.model.setTarget(nil) }
        return (rig, ids)
    }
    private func start(_ rig: Rig) async {
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        await rig.eventually("read") { rig.clock.waits == 1 }
    }
    private func again(_ rig: Rig) async {
        let waits = rig.clock.waits
        rig.clock.tick()
        await rig.eventually("read again") { rig.clock.waits == waits + 1 }
    }
    private func text(_ rig: Rig, _ id: KeptID, _ column: KeptColumn = .value) -> String { rig.model.content(id, column).text }

    // MARK: following

    func testOneStepThreeStepsAndOneBack() async {
        let (rig, ids) = rig([Self.row("one", .address(0x1000), [0x10]), Self.row("three", .address(0x1000), [0x20, 0, 8]), Self.row("back", .address(0x1000), [-0x10])],
                             [0x1000: pointer(0x2000), 0x2010: [1], 0x2020: pointer(0x3000), 0x3000: pointer(0x4000), 0x4008: [3], 0x1FF0: [9]])
        XCTAssertEqual(text(rig, ids[0]), "??")
        XCTAssertEqual(rig.model.list.address(of: ids[0]), .nowhere(.notFollowed))
        await start(rig)
        XCTAssertEqual(ids.map { text(rig, $0) }, ["1", "3", "9"])
        XCTAssertEqual(ids.map { text(rig, $0, .address) }, ["2010", "4008", "1FF0"], "where they stand now")
        XCTAssertEqual(rig.source.asked.prefix(3).map { $0.map(\.address) }, [[0x1000], [0x2020], [0x3000]], "one page for each step, each place once")
        XCTAssertEqual(rig.source.asked.count, 4)
        XCTAssertFalse(rig.source.wasOnMain)
        XCTAssertEqual(rig.model.content(ids[1], .address).hint, "1000 \u{2192} +20 \u{2192} +0 \u{2192} +8\nStep 1: +20, from the pointer at 1000 to 2020\n"
                       + "Step 2: +0, from the pointer at 2020 to 3000\nStep 3: +8, from the pointer at 3000 to 4008\nNow at 4008")
        XCTAssertTrue(rig.model.spoken(ids[2]).contains("pointer at 1000, then where it leads minus 10"), rig.model.spoken(ids[2]))
        rig.model.setFilter("+20")
        XCTAssertEqual(rig.names(), ["three"], "the steps can be looked for")
    }

    func testAHundredRowsWithFourStepsAskFiveTimes() async {
        var values: [UInt64: [UInt8]] = [:], rows: [KeptContent] = []
        for n in 0..<100 {
            let n = UInt64(n) * 0x100
            for (at, to) in [(0x1_0000, 0x2_0000), (0x2_0008, 0x3_0000), (0x3_0008, 0x4_0000), (0x4_0008, 0x5_0000)] as [(UInt64, UInt64)] { values[at + n] = pointer(to + n) }
            values[0x5_0008 + n] = [7]
            rows.append(Self.row("n", .address(0x1_0000 + n), [8, 8, 8, 8]))
        }
        let (rig, ids) = rig(rows, values)
        await start(rig)
        XCTAssertEqual(rig.source.asked.count, 5)
        XCTAssertEqual(rig.source.asked.map(\.count), [100, 100, 100, 100, 100])
        XCTAssertEqual(ids.filter { text(rig, $0) == "7" }.count, 100)
    }

    func testARowThatCountsFromAPointerRowIsFollowedAfterIt() async throws {
        let (rig, top) = rig([Self.row("top", .address(0x1000), [0x10])], [0x1000: pointer(0x2000), 0x2010: [1], 0x2014: [4], 0x2030: pointer(0x3000), 0x3002: [5]])
        let below = rig.model.add([KeptContent(name: "plain", data: KeptData(place: .afterParent(PlaceDistance(4)), kind: .uint8)),
                                   Self.row("led", .afterParent(PlaceDistance(0x20)), [2])], at: .into(try XCTUnwrap(top.first)))
        // The rows below alone: the one above them is followed for them.
        rig.model.onScreen = { below }
        await start(rig)
        XCTAssertEqual(below.map { text(rig, $0) }, ["4", "5"])
        XCTAssertEqual(rig.source.asked.map { Set($0.map(\.address)) }, [[0x1000], [0x2030], [0x2014, 0x3002]])
        // Nothing moved: both are known, and go in one page.
        await again(rig)
        XCTAssertEqual(rig.source.asked.dropFirst(3).map { Set($0.map(\.address)) }, [[0x1000, 0x2030], [0x2014, 0x3002]])
        rig.source.values = [0x1000: pointer(0x5000), 0x5014: [6], 0x5030: pointer(0x6000), 0x6002: [8], 0x2030: pointer(0x3000), 0x3002: [5]]
        await again(rig)
        XCTAssertEqual(below.map { text(rig, $0) }, ["6", "8"], "what it shows is from the same time around")
    }

    func testAPointerThatMovesShowsTheOtherValueAndMarksOnlyAnotherOne() async {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [0]), Self.row("b", .address(0x1000), [1])], [0x1000: pointer(0x2000), 0x2000: [1], 0x2001: [2], 0x3000: [1], 0x3001: [5]])
        await start(rig)
        rig.source.values[0x1000] = pointer(0x3000)
        await again(rig)
        XCTAssertEqual(ids.map { text(rig, $0) }, ["1", "5"])
        XCTAssertEqual(ids.map { text(rig, $0, .address) }, ["3000", "3001"])
        XCTAssertEqual(ids.map(rig.model.isChanged), [false, true])
    }

    func testAWayThatBreaksSaysAtWhichStep() async {
        let last = UInt64(0x7FFF_FFFF_FFFF)
        let (rig, ids) = rig([Self.row("zero", .address(0x1000), [0, 8]), Self.row("unread", .address(0x1008), [0x10, 0]), Self.row("below zero", .address(0x1010), [-0x40]),
                              Self.row("good", .address(0x1010), [0]), Self.row("last", .address(UInt64.max - 6), [0])],
                             [0x1000: pointer(0x2000), 0x2000: pointer(0), 0x1008: pointer(last), 0x1010: pointer(0x20), 0x20: [3]])
        await start(rig)
        XCTAssertEqual(ids.map { rig.model.list.address(of: $0) }, [.nowhere(.step(2)), .nowhere(.step(2)), .nowhere(.step(1)), .at(0x20), .nowhere(.step(1))])
        XCTAssertEqual(text(rig, ids[0], .address), "Step 2 of the pointers leads nowhere.")
        XCTAssertTrue(rig.model.content(ids[0], .address).hint.contains("Step 2: +8, from the pointer at 2000 to nowhere"), rig.model.content(ids[0], .address).hint)
        XCTAssertEqual(text(rig, ids[0]), "??")
        XCTAssertFalse(rig.source.asked.joined().contains { $0.address > UInt64.max - 7 })
        rig.source.values[0x2000] = pointer(0x20)
        rig.source.values[0x28] = [4]
        await again(rig)
        XCTAssertEqual(text(rig, ids[0]), "4", "it is tried anew each time")
    }

    func testASumPastTheLastAddressIsNone() throws {
        var list = KeptList()
        let step = try XCTUnwrap(PlaceDistance(exactly: Int128(UInt64.max))), path = try XCTUnwrap(KeptPath([step]))
        let ids = try list.add([KeptContent(name: "far", data: KeptData(place: .address(0x1000), kind: .number(.uint8), path: path))])
        var following = KeptFollowing(list.paths(for: ids))
        following.take([pointer(0x10)])
        XCTAssertTrue(following.pieces.isEmpty)
        XCTAssertEqual(following.answers, [.failed(step: 1)])
        var short = KeptFollowing(list.paths(for: ids))
        short.take([])
        XCTAssertEqual(short.answers, [.failed(step: 1)], "no answer is no pointer")
    }

    func testTheSignatureInTheUpperBitsIsTakenOff() async {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [1])], [0x1000: pointer(0xA5F2_8000_0000_2000), 0x2001: [6]])
        await start(rig)
        XCTAssertEqual(text(rig, ids[0]), "6")
        XCTAssertEqual(text(rig, ids[0], .address), "2001")
    }

    // MARK: answers that count for nothing

    func testALateAnswerCountsForNothing() async {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [1])], [0x1000: pointer(0x2000), 0x2001: [6]])
        rig.source.isHeld = true
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        let next = KeptTableFakeSource()
        next.values = [0x1000: pointer(0x5000), 0x5001: [9]]
        rig.model.setTarget(next)
        await rig.eventually("the next program") { rig.clock.waits == 1 }
        rig.source.answer(.gone)
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(rig.model.isGone, "the end of the program before is none of this one")
        XCTAssertEqual(text(rig, ids[0]), "9")
        XCTAssertEqual(rig.source.asked.count, 1)

        next.isHeld = true
        rig.clock.tick()
        await rig.eventually("asked again") { next.isWaitedFor }
        rig.model.programEnded()
        next.answer(.values([pointer(0x6000)]))
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(rig.model.isGone)
        XCTAssertEqual(next.asked.count, 3, "after the end nothing goes on")
        XCTAssertEqual(rig.model.list.address(of: ids[0]), .nowhere(.notFollowed))
    }

    func testTheProgramCanEndWhileItIsFollowed() async {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [1])], [:])
        rig.source.isHeld = true
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        rig.source.answer(.gone)
        await rig.eventually("ended") { rig.model.isGone }
        XCTAssertFalse(rig.model.isReading)
        XCTAssertEqual(text(rig, ids[0], .address), "1000")
    }

    func testStepsThatAreOthersByNowAreFollowedAnew() async throws {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [1])], [0x1000: pointer(0x2000), 0x2001: [6], 0x2002: [7]])
        rig.source.isHeld = true
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        XCTAssertTrue(rig.model.setPlace([ids[0]], .address(0x1000), path: KeptPath([PlaceDistance(2)])))
        rig.source.isHeld = false
        rig.source.answer(.values([pointer(0x2000)]))
        await rig.eventually("read") { rig.clock.waits == 1 }
        XCTAssertEqual(text(rig, ids[0]), "7")
        XCTAssertEqual(rig.model.list.address(of: ids[0]), .at(0x2002))
    }

    func testAListThatNeverSettlesEnds() async {
        var limits = KeptLimits()
        limits.depth = 5
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [0])], [0x1000: pointer(0x2000)], limits: limits)
        rig.source.isHeld = true
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        // Another way at each answer.
        var count = 0
        let end = ContinuousClock.now + .seconds(30)
        while rig.clock.waits == 0, ContinuousClock.now < end, count < 50 {
            if rig.source.isWaitedFor {
                count += 1
                _ = rig.model.setPlace([ids[0]], .address(0x1000), path: KeptPath([PlaceDistance(Int64(count))]))
                rig.source.answer(.values([pointer(0x2000)]))
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(rig.clock.waits, 1)
        XCTAssertEqual(count, 5, "not more often than rows can lie in one another")
    }

    // MARK: copied and saved

    func testAPointerRowThatIsCopiedKeepsItsSteps() async throws {
        let (rig, ids) = rig([Self.row("a", .address(0x1000), [0x10, -8])], [:])
        rig.model.copy([ids[0]])
        let new = rig.model.paste(after: [ids[0]])
        XCTAssertEqual(new.first.flatMap { rig.model.list[$0]?.data }, rig.model.list[ids[0]]?.data)
        let file = try KeptFile(reading: KeptFile(rig.model.list).written())
        let other = Rig()
        XCTAssertTrue(other.model.open(file))
        XCTAssertEqual(other.model.children[nil]?.first.flatMap { other.model.list[$0]?.data?.path }, KeptPath([PlaceDistance(0x10), PlaceDistance(-8)]))
    }
}
