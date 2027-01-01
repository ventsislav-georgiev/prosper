import Foundation
@testable import ImageUsesCore
@testable import ProcessMemoryCore
import XCTest

/// #3623: the places in a library's own data that its code uses.
final class ImageUsesDataTests: XCTestCase {
    private typealias A = ArmWord
    private typealias M = ImageUsesMaker
    private typealias R = ImageUsesRig

    /// Code that names each of these places once, in this order, and a stub that reads the slot of an import.
    private static func maker(_ targets: [UInt64], base: UInt64 = M.base) -> M {
        var code: [UInt32] = targets.enumerated().map { A.adr(0, 0x1000 + UInt64($0) * 4, $1) } + [A.ret]
        code += [UInt32](repeating: A.nop, count: 32 - code.count)
        let pointers = M.bytes(base + 0x4108) + M.bytes(base + 0x4120)
        var maker = M(sections: [
            .init(name: "__text", at: 0x1000, bytes: M.words(code), flags: M.code),
            .init(name: "__stubs", at: 0x1800, bytes: M.words([A.adrp(16, 0x1800, 0x4180), A.ldr(16, 16, 0x4180), 0xD61F_0200]), flags: M.stubs, step: 12),
            .init(name: "__cstring", at: 0x2000, bytes: Array("Hello there".utf8) + [0], flags: M.texts),
            .init(name: "__got", at: 0x4000, bytes: [UInt8](repeating: 0, count: 16), flags: 6),
            .init(name: "__data", at: 0x4100, bytes: [UInt8](repeating: 0, count: 16) + pointers + [UInt8](repeating: 0, count: 0x60)),
            .init(name: "__cfstring", at: 0x4200, bytes: [UInt8](repeating: 0, count: 32)),
            .init(name: "__bss", at: 0x6000, bytes: [], flags: 1, size: 0x100),
        ], starts: [0x1000])
        maker.base = base
        maker.stubNames = ["_puts"]
        return maker
    }
    /// Data three times, code, a text, a slot, an imported name's slot, a constant string, empty room, and the last byte of the data.
    private static let targets: [UInt64] = [0x4100, 0x6010, 0x4100, 0x4108, 0x1040, 0x2000, 0x4008, 0x4180, 0x4200, 0x4100, 0x13FFF]
    private static func lines(_ page: ImageUsesPage<ImageDataTarget>, _ base: UInt64 = M.base) -> [String] { page.rows.map { "\(R.hex($0.address, base)) \($0.count)" } }
    private static let wanted = ["4100 3", "4108 2", "6010 1", "13fff 1"]

    func testOnlyPlacesInTheDataAreListedWithAllTheirUses() throws {
        let uses = try R.read(Self.maker(Self.targets)), page = uses.dataTargets()
        XCTAssertNotNil(uses.importedName(at: M.base + 0x4180), "the rig has an import's slot outside of the sections for them")
        XCTAssertEqual(uses.count(of: M.base + 0x1040..<M.base + 0x1041), 1, "the code target is in the index")
        XCTAssertEqual(uses.count(of: M.base + 0x4120..<M.base + 0x4121), 1, "and what only a pointer leads to")
        XCTAssertEqual(Self.lines(page), Self.wanted)
        XCTAssertNil(page.next)
        for one in page.rows { XCTAssertEqual(one.count, uses.count(of: one.address..<one.address + 1), "as Used By counts") }
        XCTAssertEqual(Self.lines(try R.read(Self.maker([0x2000, 0x1040])).dataTargets()), [])
    }

    func testPagesJoinWithoutAHoleOrADouble() throws {
        let uses = try R.read(Self.maker(Self.targets))
        for limit in 1...5 {
            var all: [String] = [], next: Int? = 0, pages = 0
            while let from = next, pages < 20 {
                let page = uses.dataTargets(from: from, limit: limit)
                XCTAssertLessThanOrEqual(page.rows.count, limit)
                all += Self.lines(page)
                next = page.next
                pages += 1
            }
            XCTAssertEqual(all, Self.wanted, "\(limit)")
        }
        XCTAssertEqual(uses.dataTargets(from: .max).rows, [])
        XCTAssertEqual(Self.lines(uses.dataTargets(from: .min, limit: .min)), ["4100 3"])
    }

    func testTheRangeAndTheSmallestCount() throws {
        let uses = try R.read(Self.maker(Self.targets)), base = M.base
        func lines(_ low: UInt64, _ high: UInt64, _ least: Int = 1) -> [String] { Self.lines(uses.dataTargets(in: base + low...base + high, least: least)) }
        XCTAssertEqual(lines(0x4100, 0x4100), ["4100 3"])
        XCTAssertEqual(lines(0x4101, 0x6010), ["4108 2", "6010 1"], "both ends count")
        XCTAssertEqual(lines(0, 0x6000), ["4100 3", "4108 2"], "over more than one segment")
        XCTAssertEqual(lines(0x6011, 0xFF_FFFF), ["13fff 1"])
        XCTAssertEqual(lines(0x20_0000, 0x30_0000), [])
        XCTAssertEqual(Self.lines(uses.dataTargets(in: 0...base - 1)), [])
        XCTAssertEqual(lines(0, 0xFF_FFFF, 2), ["4100 3", "4108 2"])
        XCTAssertEqual(lines(0, 0xFF_FFFF, 4), [])
    }

    /// No library lies further up than 2^63; the question may.
    func testTheLastAddress() throws {
        let base: UInt64 = 1 << 63 - 0x1_4000, uses = try R.read(Self.maker(Self.targets, base: base))
        // So far up a pointer in the data is not followed: only its lower 47 bits count (ImageUsesWork). What code names is.
        XCTAssertEqual(Self.lines(uses.dataTargets(), base), ["4100 3", "4108 1", "6010 1", "13fff 1"])
        XCTAssertEqual(uses.dataTargets().rows.last?.address, 1 << 63 - 1)
        XCTAssertEqual(Self.lines(uses.dataTargets(in: 1 << 63 - 1...UInt64.max), base), ["13fff 1"])
        XCTAssertEqual(uses.dataTargets(in: UInt64.max...UInt64.max).rows, [])
    }

    func testAnIndexThatLacksSomethingSaysSo() throws {
        let uses = try R.read(Self.maker(Self.targets), .init(references: 3))
        XCTAssertFalse(uses.isComplete)
        XCTAssertTrue(uses.gaps.contains(.references))
        XCTAssertLessThan(uses.dataTargets().rows.reduce(0) { $0 + $1.count }, 7)
    }

    /// A million uses: a quarter calls, the others of 150,000 places.
    func testTheFirstPageOfAMillionUses() throws {
        var maker = Self.maker([])
        maker.dataSize = 0xF_C000
        let (_, table) = try R.table(maker.build()), layout = try ImageUsesLayout(table.head), count = 1_000_000
        var finds = ImageUsesFinds()
        finds.rows = (0..<count).map { one in
            let isCall = one % 4 == 0, target = isCall ? 0x1000 + UInt32(one % 32) * 4 : 0x4400 + UInt32(one * 7_919 % 200_000) * 4
            return ImageUseRow(user: UInt32(one / 250), target: target, kind: isCall ? ImageUseKind.call.rawValue : ImageUseKind.data.rawValue)
        }
        let uses = ImageUses(table.head, layout, finds, names: [], starts: [], .init()), clock = ContinuousClock()
        var page = uses.dataTargets(), times: [Duration] = []
        for _ in 0..<20 { times.append(clock.measure { page = uses.dataTargets() }) }
        let fastest = try XCTUnwrap(times.min()), slowest = try XCTUnwrap(times.max())
        print("#3623 first page of \(count) uses: \(fastest) to \(slowest)")
        XCTAssertEqual(page.rows.count, 200)
        XCTAssertEqual(page.rows.first?.address, M.base + 0x4404)
        XCTAssertLessThan(fastest, .milliseconds(500), "far over what was measured: it does not walk through all uses")
        var all = 0, next: Int? = 0
        while let from = next { let one = uses.dataTargets(from: from, limit: 1_000); all += one.rows.reduce(0) { $0 + $1.count }; next = one.next }
        XCTAssertEqual(all, count / 4 * 3)
    }
}
