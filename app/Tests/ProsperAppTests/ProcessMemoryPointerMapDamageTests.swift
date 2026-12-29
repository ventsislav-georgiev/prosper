import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3186: a file that is no map, or not whole any more, is refused or answers inside its limits.
final class ProcessMemoryPointerMapDamageTests: XCTestCase {
    private var file = URL(fileURLWithPath: "/")
    private var good: [UInt8] = []

    override func setUpWithError() throws {
        file = tempDir("damage").appendingPathComponent("maps/a.map")
        try PointerMapRig.write(PointerMapRig.pairs(200, seed: 20), to: file)
        good = [UInt8](try Data(contentsOf: file))
    }

    /// Both sums made right again, as somebody else's program could.
    private func mended(_ bytes: [UInt8]) -> [UInt8] {
        var bytes = bytes
        func put(_ sum: UInt64, _ at: Int) { withUnsafeBytes(of: sum.littleEndian) { bytes.replaceSubrange(at..<at + 8, with: $0) } }
        let tables = 256 + 2 * 16 * 200
        if bytes.count > tables { put(bytes[tables...].withUnsafeBytes(PointerMapHead.sum), 64) }
        put(bytes[..<248].withUnsafeBytes(PointerMapHead.sum), 248)
        return bytes
    }

    /// Nil: it opened, and answered every question. A read outside would end the test program.
    private func refusal(_ bytes: [UInt8]) throws -> PointerMapFault? {
        try Data(bytes).write(to: file)
        return PointerMapRig.fault {
            let map = try PointerMap(opening: file)
            _ = PointerMapRig.fault { try map.check() }
            for address in [0, 0x1_0000, 0x1_1010, 0x7000_0000_0000, .max - 5, .max] as [UInt64] {
                for pair in map.pairs(pointingInto: PointerMap.range(around: address, below: 0x1000, above: 0x1000)) {
                    _ = map.value(at: pair.place)
                }
                _ = map.region(of: address)
                if let spot = map.spot(of: address) { XCTAssertEqual(map.address(of: spot), address) }
            }
            XCTAssertLessThanOrEqual(map.pairs(pointingInto: 0 ... .max).count, map.count)
        }
    }

    func testEveryByteOfTheHead() throws {
        XCTAssertEqual(mended(good), good, "the sums are where these rows take them to be")
        for at in 0..<256 {
            for change in [0xFF, 1, 0x80] as [UInt8] {
                var bytes = good
                bytes[at] ^= change
                let wanted: PointerMapFault = at < 12 ? .notAMap : at < 16 ? .newer : .damaged
                // Version 1 with its lowest bit gone is 0: no newer one.
                XCTAssertEqual(try refusal(bytes), at == 12 && change == 1 ? .damaged : wanted, "byte \(at)")
                let again = try refusal(mended(bytes))
                // When it was made, the mask, the sum of the pairs, and what is kept free: nothing else may differ.
                let mayDiffer = (16..<32).contains(at) || (56..<72).contains(at) || at >= 200
                if again == nil { XCTAssertTrue(mayDiffer, "byte \(at)") }
            }
        }
        // Each number of the head at its worst.
        for at in stride(from: 16, to: 248, by: 8) {
            for number in [0, 1, .max, .max - 15, 1 << 63, 1 << 60, 1 << 59, UInt64(good.count), UInt64(good.count) + 1] as [UInt64] {
                var bytes = good
                withUnsafeBytes(of: number.littleEndian) { bytes.replaceSubrange(at..<at + 8, with: $0) }
                _ = try refusal(mended(bytes))
            }
        }
    }

    func testEveryByteOfTheOtherParts() throws {
        let tables = 256 + 2 * 16 * 200
        var opened = 0
        for at in tables..<good.count {
            for change in [0xFF, 1] as [UInt8] {
                var bytes = good
                bytes[at] ^= change
                XCTAssertEqual(try refusal(bytes), .damaged, "byte \(at)")
                if try refusal(mended(bytes)) == nil { opened += 1 }
            }
        }
        XCTAssertGreaterThan(opened, 0, "the sums were made right")
    }

    func testAFileThatIsCutOrLonger() throws {
        let head = try good.withUnsafeBytes { try PointerMapHead(reading: $0) }
        let edges = try XCTUnwrap(head.layout).parts.map { Int($0.place) } + [good.count]
        for edge in edges {
            for length in [edge - 1, edge, edge + 1] where length != good.count {
                let bytes = length < good.count ? Array(good[..<length]) : good + [0]
                XCTAssertEqual(try refusal(bytes), .damaged, "\(length) bytes")
                if length > 256 { XCTAssertEqual(try refusal(mended(bytes)), .damaged, "\(length) bytes") }
            }
        }
        for length in [0, 1, 7] { XCTAssertEqual(try refusal(Array(good[..<length])), .notAMap) }
        for length in [8, 11, 12, 15, 16, 255] { XCTAssertEqual(try refusal(Array(good[..<length])), .damaged) }
    }

    func testRandomBytes() throws {
        var random = PointerMapSeed(state: 21)
        for round in 0..<300 {
            var bytes = good
            // Everything, everything but the head, or some of it.
            let from = [0, 256, Int(random.next() % UInt64(good.count))][round % 3]
            for at in from..<min(good.count, round % 3 == 2 ? from + 40 : good.count) { bytes[at] = UInt8(truncatingIfNeeded: random.next()) }
            let fault = try refusal(mended(bytes))
            if round % 3 == 0 { XCTAssertEqual(fault, .notAMap) }
        }
    }

    func testDamagedPairsOpenAndOnlyTheFullCheckFindsThem() throws {
        var random = PointerMapSeed(state: 22)
        let pairs = 256..<256 + 2 * 16 * 200
        var changes: [[UInt8]] = pairs.filter { $0 % 7 == 0 }.map { var bytes = good; bytes[$0] ^= 0x10; return bytes }
        var noise = good
        for at in pairs { noise[at] = UInt8(truncatingIfNeeded: random.next()) }
        // One pair twice: sorted, but not strictly.
        var double = good
        double.replaceSubrange(256 + 16..<256 + 32, with: good[256..<256 + 16])
        changes += [noise, double]
        for bytes in changes {
            XCTAssertNil(try refusal(bytes))
            XCTAssertEqual(PointerMapRig.fault { try PointerMap(opening: file).check() }, .damaged)
        }
    }

    func testTheFullCheckCanBeCancelledAtEachQuestion() throws {
        try Data(good).write(to: file)
        let map = try PointerMap(opening: file)
        var asked = 0
        try map.check { asked += 1; return false }
        XCTAssertGreaterThanOrEqual(asked, 3)
        for step in 1...max(asked, 1) {
            var now = 0
            XCTAssertEqual(PointerMapRig.fault { try map.check { now += 1; return now == step } }, .cancelled)
        }
    }

    func testWhatIsNoFileOfOurs() throws {
        let folder = file.deletingLastPathComponent()
        let link = folder.appendingPathComponent("link"), pipe = folder.appendingPathComponent("pipe")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        for (url, wanted) in [(folder.appendingPathComponent("none"), .missing), (file.appendingPathComponent("in-a-file"), .missing),
                              (folder, .notAMap), (link, .notAMap), (pipe, .notAMap)] as [(URL, PointerMapFault)] {
            XCTAssertEqual(PointerMapRig.fault { _ = try PointerMap(opening: url) }, wanted, url.lastPathComponent)
        }
        XCTAssertEqual(chmod(file.path, 0), 0)
        XCTAssertEqual(PointerMapRig.fault { _ = try PointerMap(opening: file) }, .cannotRead)
    }

    /// With a mapping of the file itself this row would end the test program.
    func testAnOpenMapAnswersAfterItsFileWasCutOverwrittenOrDeleted() throws {
        var copied = PointerMapCalls()
        copied.clone = { _, _ in errno = ENOTSUP; return -1 }
        for calls in [PointerMapCalls(), copied] {
            try Data(good).write(to: file)
            // Locked in the Finder: the clone is locked too, and still leaves no name behind.
            XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
            let map = try PointerMap(opening: file, calls: calls)
            XCTAssertEqual(chflags(file.path, 0), 0)
            XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"])
            let before = Set(PointerMapRig.pairs(200, seed: 20))

            let descriptor = open(file.path, O_RDWR)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            let noise = [UInt8](repeating: 0xEE, count: good.count)
            XCTAssertEqual(pwrite(descriptor, noise, noise.count, 0), noise.count)
            XCTAssertNil(PointerMapRig.fault { try map.check() }, "overwritten")
            XCTAssertEqual(ftruncate(descriptor, 0), 0)
            close(descriptor)
            XCTAssertNil(PointerMapRig.fault { try map.check() }, "cut")
            try FileManager.default.removeItem(at: file)
            XCTAssertTrue(Set(map.pairs(pointingInto: 0 ... .max)) == before, "deleted")
        }
    }

    func testACopyThatCannotBeMadeIsRefused() throws {
        for (code, wanted) in [(ENOSPC, .diskFull), (EIO, .cannotRead)] as [(Int32, PointerMapFault)] {
            for step in 1...2 {
                let steps = PointerMapSteps()
                var calls = steps.calls
                let clone = calls.clone
                calls.clone = { original, _ in _ = clone(original, "/dev/null/none"); return -1 }
                steps.at(step, code: code)
                XCTAssertEqual(PointerMapRig.fault { _ = try PointerMap(opening: file, calls: calls) }, wanted, "step \(step)")
                XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"])
            }
        }
    }
}
