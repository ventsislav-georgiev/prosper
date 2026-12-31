import XCTest
@testable import ProcessMemoryCore

/// #3445: the way of a find through the readable regions, and what one piece holds.
final class ByteFindTests: XCTestCase {
    static let en = Locale(identifier: "en_US")
    static func region(_ start: UInt64, _ size: UInt64, _ rights: vm_prot_t = 3) -> MachRegion {
        MachRegion(memory: MemoryRegion(start: start, size: size), protection: rights, tag: 0)
    }
    private func wanted(_ text: String, _ kind: ByteWanted.Kind = .bytes, ignoresCase: Bool = false) throws -> ByteWanted {
        try ByteWanted(text, kind, ignoresCase: ignoresCase, locale: Self.en)
    }
    /// Looks in made-up memory till the first hit; also how many pieces it took and whether it went around.
    private func look(_ wanted: ByteWanted, _ memory: [UInt64: [UInt8]], from place: UInt64, _ way: ByteFind.Way = .next, size: UInt64 = 8) -> (hit: ClosedRange<UInt64>?, isAround: Bool) {
        var find = ByteFind(wanted, in: ByteRegions(memory.map { Self.region($0.key, UInt64($0.value.count)) }), from: place, way, size: size), steps = 0
        while case .piece(let piece) = find.next() {
            steps += 1
            guard steps < 10_000 else { XCTFail("it has no end"); return (nil, false) }
            let bytes = (piece.read.lowerBound...piece.read.upperBound).compactMap { address in
                memory.lazy.compactMap { start, bytes in address >= start && address - start < UInt64(bytes.count) ? bytes[Int(address - start)] : nil }.first
            }
            XCTAssertEqual(UInt64(bytes.count), piece.read.upperBound - piece.read.lowerBound + 1, "it reads only what is there")
            if let hit = wanted.hit(in: [(bytes.count, bytes)], from: piece.read.lowerBound, starts: piece.starts, last: way == .back) { return (hit, piece.isAround) }
        }
        XCTAssertEqual(find.done, find.all, "it looked through all of it")
        return (nil, false)
    }

    func testRegionsByAddress() {
        let all = ByteRegions([Self.region(0x3000, 0x100), Self.region(0x1000, 0x100), Self.region(0x1080, 0x100), Self.region(0x5000, 0), Self.region(.max - 1, 9)])
        XCTAssertEqual(all.all.map(\.memory.start), [0x1000, 0x3000], "in order; none over another, none empty, none past the end")
        XCTAssertEqual(all.region(at: 0x10FF)?.memory.start, 0x1000)
        XCTAssertEqual(all.region(at: 0x3000)?.memory.start, 0x3000)
        for address in [0, 0xFFF, 0x1100, 0x3100, .max] as [UInt64] { XCTAssertTrue(all.region(at: address) == nil, "\(address)") }
    }

    func testAPointerWithoutItsSignature() throws {
        let plain = try XCTUnwrap(BytePointer.address([0x10, 0x32, 0x54, 0x76, 0x01, 0, 0, 0]))
        XCTAssertEqual(plain.address, 0x1_7654_3210)
        XCTAssertFalse(plain.isMarked)
        let signed = try XCTUnwrap(BytePointer.address([0x10, 0x32, 0x54, 0x76, 0x01, 0, 0x2C, 0xA9]))
        XCTAssertEqual(signed.address, 0x1_7654_3210)
        XCTAssertTrue(signed.isMarked)
        XCTAssertTrue(BytePointer.address([1, 2, 3]) == nil)
    }

    func testNextAndBackGoOnFromThePlaceAndAroundAgain() throws {
        var low = [UInt8](repeating: 0, count: 40), high = low
        (low[4], low[30], high[7]) = (9, 9, 9)
        let memory = [0x100 as UInt64: low, 0x900: high], nine = try wanted("09")
        func start(_ place: UInt64, _ way: ByteFind.Way) -> UInt64? { look(nine, memory, from: place, way).hit?.lowerBound }
        XCTAssertEqual(start(0x100, .next), 0x104)
        XCTAssertEqual(start(0x104, .next), 0x11E, "the hit it stands on does not count")
        XCTAssertEqual(start(0x11E, .next), 0x907, "over the gap")
        XCTAssertEqual(start(0x907, .back), 0x11E)
        XCTAssertEqual(start(0x11E, .back), 0x104)
        XCTAssertTrue(look(nine, memory, from: 0x907).isAround)
        XCTAssertEqual(start(0x907, .next), 0x104, "around again")
        XCTAssertEqual(start(0x104, .back), 0x907, "around again, the other way")
        XCTAssertFalse(look(nine, memory, from: 0x104).isAround)
        XCTAssertEqual(start(0, .back), 0x907)
        XCTAssertEqual(start(.max, .next), 0x104)
        let one = [0x100 as UInt64: [0, 0, 9, 0] as [UInt8]]
        for way in [ByteFind.Way.next, .back] { XCTAssertEqual(look(nine, one, from: 0x102, way).hit?.lowerBound, 0x102, "the only one is found again, last of all") }
        XCTAssertTrue(look(try wanted("77"), memory, from: 0x110).hit == nil)
    }

    func testAHitOverTheBorderOfTwoPiecesAndOfTwoRegionsIsFound() throws {
        let three = try wanted("01 02 03")
        for place in 1...20 {
            var bytes = [UInt8](repeating: 0, count: 24)
            bytes.replaceSubrange(place..<place + 3, with: [1, 2, 3])
            let whole: [UInt64: [UInt8]] = [0x100: bytes], two: [UInt64: [UInt8]] = [0x100: Array(bytes[..<10]), 0x10A: Array(bytes[10...])]
            for way in [ByteFind.Way.next, .back] {
                XCTAssertEqual(look(three, whole, from: 0x100, way).hit, 0x100 + UInt64(place)...0x102 + UInt64(place), "\(place)")
                XCTAssertEqual(look(three, two, from: 0x100, way).hit?.lowerBound, 0x100 + UInt64(place), "\(place), regions side by side")
            }
        }
    }

    func testItStopsAtItsLimitAndGoesOn() throws {
        var find = ByteFind(try wanted("01"), in: ByteRegions([Self.region(0x1000, 100)]), from: 0xFFF, .next, limit: 40, size: 16), sizes: [UInt64] = []
        func run() -> ByteFind.Step {
            while true {
                let step = find.next()
                guard case .piece(let piece) = step, sizes.count < 100 else { return step }
                sizes.append(piece.starts.upperBound - piece.starts.lowerBound + 1)
            }
        }
        XCTAssertEqual(run(), .limit)
        XCTAssertEqual(sizes, [16, 16, 8])
        XCTAssertEqual(find.done, 40)
        XCTAssertEqual(run(), .limit, "till it is told to go on")
        find.goOn()
        XCTAssertEqual(run(), .limit)
        find.goOn()
        XCTAssertEqual(run(), .end)
        XCTAssertEqual(sizes.reduce(0, +), 100)
        XCTAssertEqual(find.all, 100)
        XCTAssertEqual(ByteFind.limit, 256 << 20)
    }

    func testNoHitGoesOverAHole() throws {
        let two = try wanted("01 02")
        func hit(_ parts: [(count: Int, bytes: [UInt8]?)]) -> UInt64? { two.hit(in: parts, from: 0x100, starts: 0x100...0x1FF, last: false)?.lowerBound }
        XCTAssertEqual(hit([(2, [0, 1]), (2, [2, 0])]), 0x101)
        XCTAssertNil(hit([(2, [0, 1]), (4, nil), (2, [2, 0])]))
        XCTAssertEqual(hit([(4, nil), (3, [0, 1, 2])]), 0x105, "behind the hole the addresses are right")
        XCTAssertNil(two.hit(in: [(3, [1, 2, 0])], from: 0x100, starts: 0x101...0x102, last: false), "it began before")
        XCTAssertNil(hit([]))
    }

    func testWhatCanBeLookedFor() throws {
        func hit(_ wanted: ByteWanted, _ bytes: [UInt8]) -> ClosedRange<UInt64>? { wanted.hit(in: [(bytes.count, bytes)], from: 0, starts: 0...UInt64(bytes.count - 1), last: false) }
        XCTAssertEqual(hit(try wanted("Key", .text), [0] + Array("Key".utf8)), 1...3)
        XCTAssertNil(hit(try wanted("Key", .text), [0] + Array("kEY".utf8)))
        XCTAssertEqual(hit(try wanted("Key", .text, ignoresCase: true), [0] + Array("kEY".utf8)), 1...3)
        XCTAssertEqual(hit(try wanted("Key", .text), [0, 0x4B, 0, 0x65, 0, 0x79, 0]), 1...6, "two bytes for each letter")
        XCTAssertEqual(hit(try wanted("1F ?? 0A"), [0x1F, 0x1F, 0x33, 0x0A]), 1...3)
        XCTAssertEqual(hit(try wanted("-2", .number(.int32)), [0, 0xFE, 0xFF, 0xFF, 0xFF]), 1...4)
        XCTAssertEqual(hit(try wanted("1.5", .number(.float)), [0, 0, 0, 0xC0, 0x3F]), 1...4)
        for (text, kind) in [("", .text), ("GG", .bytes), ("", .bytes), ("300", .number(.uint8)), ("x", .number(.double))] as [(String, ByteWanted.Kind)] {
            XCTAssertThrowsError(try wanted(text, kind), text) { XCTAssertFalse((($0 as? ByteWantedFault)?.words ?? "").isEmpty) }
        }
        XCTAssertFalse("\(try wanted("secret", .text))".contains("secret"))
    }

    func testANewReadingGoesIntoWhatWasSeen() {
        let old = SeenBytes(start: 10, bytes: [0, 1, 2, 3])
        XCTAssertEqual(old.renewed(by: SeenBytes(start: 11, bytes: [9, nil])), SeenBytes(start: 10, bytes: [0, 9, nil, 3]))
        XCTAssertEqual(old.renewed(by: SeenBytes(start: 8, bytes: [7, 7, 7])), SeenBytes(start: 10, bytes: [7, 1, 2, 3]))
        XCTAssertEqual(old.renewed(by: SeenBytes(start: 14, bytes: [7])), old)
    }
}
