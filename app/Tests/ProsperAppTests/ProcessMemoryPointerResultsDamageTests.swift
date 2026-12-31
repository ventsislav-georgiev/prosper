import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3193: a file that holds no paths, or not whole any more, is refused or answers inside its limits.
final class ProcessMemoryPointerResultsDamageTests: XCTestCase {
    private typealias Rig = PointerResultsRig
    private var folder = URL(fileURLWithPath: "/")
    private var file = URL(fileURLWithPath: "/")
    private var map: PointerMap?
    private var good: [UInt8] = []
    private let count = 50, row = 56
    /// Where the settings begin.
    private var tables: Int { 256 + count * row }

    override func setUpWithError() throws {
        folder = tempDir("damage")
        file = folder.appendingPathComponent("paths/a.paths")
        let map = try Rig.map(folder)
        self.map = map
        good = try Rig.write(Rig.paths(count, depth: 5, seed: 30), to: file, map)
    }

    private func put(_ number: UInt64, _ at: Int, _ bytes: inout [UInt8]) {
        withUnsafeBytes(of: number.littleEndian) { bytes.replaceSubrange(at..<at + 8, with: $0) }
    }

    /// The sums of the tables and the head made right again, as somebody else's program could.
    private func mended(_ bytes: [UInt8]) -> [UInt8] {
        var bytes = bytes
        if bytes.count > tables { put(bytes[tables...].withUnsafeBytes(PointerMapHead.sum), 104, &bytes) }
        put(bytes[..<248].withUnsafeBytes(PointerMapHead.sum), 248, &bytes)
        return bytes
    }

    /// Nil: it opened, and answered every question. A read outside would end the test program.
    private func refusal(_ bytes: [UInt8]) throws -> PointerMapFault? {
        try Data(bytes).write(to: file)
        let map = try XCTUnwrap(map)
        return PointerMapRig.fault {
            let results = try PointerResults(opening: file)
            _ = PointerMapRig.fault { try results.check() }
            let match = results.match(map)
            for path in results.rows(0..<min(results.count, 200)) {
                guard let path else { continue }
                XCTAssertTrue(results.libraries.indices.contains(path.library)
                    && results.libraries[path.library].segments.indices.contains(path.segment)
                    && (1...results.settings.depth).contains(path.offsets.count))
                _ = match.path(path).flatMap { map.address(of: $0.start) }
                _ = results.distance(of: path)
            }
            _ = results.row(results.count - 1)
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
                // The map's time and program, the address, another end, the sum of the rows, what the paths were checked against
                // and what is kept free; and the sum of the tables, which was just made right again.
                let mayDiffer = (16..<57).contains(at) || (72..<80).contains(at) || (104..<112).contains(at) || at >= 120
                if try refusal(mended(bytes)) == nil { XCTAssertTrue(mayDiffer, "byte \(at)") }
            }
        }
        // Each number of the head at its worst.
        for at in stride(from: 16, to: 248, by: 8) {
            for number in [0, 1, .max, .max - 15, 1 << 63, 1 << 61, 1 << 58, UInt64(good.count), UInt64(good.count) + 1] as [UInt64] {
                var bytes = good
                put(number, at, &bytes)
                _ = try refusal(mended(bytes))
            }
        }
        // Rows of another size that would end at the same place: the settings have the last word.
        var bytes = good
        bytes[60] = 3
        put(UInt64(count * row / 40), 64, &bytes)
        XCTAssertEqual(try refusal(mended(bytes)), .damaged)
    }

    func testEveryByteOfTheSettingsAndLibraries() throws {
        var opened = 0
        // The distance of the last segment is the end of the file, so the walk goes over it.
        let last = try XCTUnwrap(PointerResults(opening: file).libraries.last?.segments.last).distance
        XCTAssertEqual(good.suffix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }, last)
        for at in tables..<good.count {
            for change in [0xFF, 1] as [UInt8] {
                var bytes = good
                bytes[at] ^= change
                XCTAssertEqual(try refusal(bytes), .damaged, "byte \(at)")
                if try refusal(mended(bytes)) == nil { opened += 1 }
            }
        }
        XCTAssertGreaterThan(opened, 0, "the sums were made right")

        // Settings that can be read and are not to be used. Of the same length, so all else stays right.
        let text = String(decoding: good[tables...], as: UTF8.self)
        for (old, new, wanted) in [("\"version\":1", "\"version\":2", .newer), ("\"version\":1", "\"version\":0", .damaged),
                                   ("\"depth\":5", "\"depth\":4", .damaged), ("\"depth\":5", "\"depth\":0", .damaged),
                                   ("\"step\":4", "\"step\":3", .damaged),
                                   ("\"step\":4", "\"step\":8", nil)] as [(String, String, PointerMapFault?)] {
            let found = try XCTUnwrap(text.range(of: old)), at = tables + text.utf8.distance(from: text.startIndex, to: found.lowerBound)
            var bytes = good
            bytes.replaceSubrange(at..<at + old.utf8.count, with: Array(new.utf8))
            XCTAssertEqual(try refusal(mended(bytes)), wanted, new)
        }
    }

    /// #3258: any 8 bytes can stand where the distance of a segment from its library is.
    func testADistanceNoAddressCanHave() throws {
        for (distance, offset, sum) in [(.max, 0, .max), (.max, 1, nil), (.max - 0xFFE, 0xFFF, nil), (.max - 0xFFF, 0xFFF, .max),
                                        (1 << 63, 0xFFF, 1 << 63 + 0xFFF)] as [(UInt64, UInt64, UInt64?)] {
            let what = "\(distance) and \(offset)", path = PointerPath(start: .init(library: 0, segment: 0, offset: offset), offsets: [8])
            var bytes = try Rig.write(Array(repeating: path, count: count), to: file, try XCTUnwrap(map))
            // The last 8 bytes of the file: there is one segment.
            put(distance, bytes.count - 8, &bytes)
            XCTAssertNil(try refusal(mended(bytes)), what)
            let results = try PointerResults(opening: file), row = try XCTUnwrap(results.row(0), what)
            XCTAssertEqual(results.libraries.first?.segments.first?.distance, distance, what)
            XCTAssertEqual(results.distance(of: row), sum, what)
            XCTAssertEqual(PointerMapRig.fault { try results.check() }, sum == nil ? .damaged : nil, what)
        }
    }

    func testTablesThatAreTooLargeOrSayWhatCannotBe() throws {
        // Zeros nobody touches, so this takes no room.
        let most = Int(PointerResultsHead.tableLimit), room = try XCTUnwrap(calloc(256 + most + 1, 1))
        defer { free(room) }
        let settings = Int(PointerResultsHead.settingsLimit)
        for (first, second, wanted) in [(settings, most - settings, nil), (settings + 1, 0, .damaged),
                                        (settings, most - settings + 1, .damaged)] as [(Int, Int, PointerMapFault?)] {
            var head = PointerResultsHead()
            (head.settingsLength, head.libraries.length) = (UInt64(first), UInt64(second))
            try XCTUnwrap(head.encoded()).withUnsafeBytes { room.copyMemory(from: try XCTUnwrap($0.baseAddress), byteCount: 256) }
            XCTAssertEqual(PointerMapRig.fault {
                _ = try PointerResultsHead(reading: UnsafeRawBufferPointer(start: room, count: 256 + first + second))
            }, wanted, "\(first), \(second)")
        }

        let program = PointerResultsLibrary(path: "a", name: "", uuid: nil, isProgram: true, isApple: false)
        for (libraries, wanted) in [([program], nil), ([program, program], .damaged)] as [([PointerResultsLibrary], PointerMapFault?)] {
            var head = PointerResultsHead(), tables = PointerResultsTables(settings: Rig.settings(1))
            tables.libraries = libraries
            let bytes = try tables.encoded(into: &head)
            XCTAssertEqual(PointerMapRig.fault {
                _ = try bytes.withUnsafeBytes { try PointerResultsTables(reading: $0, head: head) }
            }, wanted)
            // The flags stand behind two lengths and one letter.
            var other = bytes
            other[Int(head.settingsLength) + 9] |= 4
            head.tableSum = other.withUnsafeBytes(PointerMapHead.sum)
            XCTAssertEqual(PointerMapRig.fault {
                _ = try other.withUnsafeBytes { try PointerResultsTables(reading: $0, head: head) }
            }, .damaged)
        }
    }

    func testAFileThatIsCutOrLonger() throws {
        for edge in [256, 256 + row, tables, good.count] {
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
        var random = PointerMapSeed(state: 31)
        for round in 0..<300 {
            var bytes = good
            // Everything, everything but the head, or some of it.
            let from = [0, 256, Int(random.next() % UInt64(good.count))][round % 3]
            for at in from..<min(good.count, round % 3 == 2 ? from + 40 : good.count) { bytes[at] = UInt8(truncatingIfNeeded: random.next()) }
            let fault = try refusal(mended(bytes))
            if round % 3 == 0 { XCTAssertEqual(fault, .notAMap) }
        }
    }

    func testDamagedRowsOpenAndTheFullCheckFindsThem() throws {
        var random = PointerMapSeed(state: 32), changes: [(String, [UInt8])] = []
        for at in 256..<tables {
            var bytes = good
            bytes[at] ^= [1, 0x80, 0xFF][at % 3]
            changes.append(("byte \(at)", bytes))
        }
        var noise = good, swapped = good, empty = good
        for at in 256..<tables { (noise[at], empty[at]) = (UInt8(truncatingIfNeeded: random.next()), 0) }
        for at in 256..<256 + row { swapped.swapAt(at, at + row) }
        XCTAssertNotEqual(swapped, good)
        changes += [("noise", noise), ("two rows changed places", swapped), ("zeros", empty)]
        for (what, bytes) in changes {
            XCTAssertNil(try refusal(bytes), what)
            XCTAssertEqual(PointerMapRig.fault { try PointerResults(opening: file).check() }, .damaged, what)
        }
        // By the sum alone these would be right: whoever wrote them made it so.
        for (what, word, index) in [("no library", PointerResultsRow.first(library: 3, segment: 0, count: 1), 0),
                                    ("no segment", PointerResultsRow.first(library: 0, segment: 9, count: 1), 0),
                                    ("no steps", PointerResultsRow.first(library: 0, segment: 0, count: 0), 0),
                                    ("too many steps", PointerResultsRow.first(library: 0, segment: 0, count: 6), 0),
                                    // The first path has one step.
                                    ("something behind the offsets", 1, 3)] as [(String, UInt64, Int)] {
            var bytes = good, sum: UInt64 = 0
            put(word, 256 + index * 8, &bytes)
            for at in stride(from: 256, to: tables, by: 8) {
                sum = PointerResultsRow.sum(sum, bytes[at..<at + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) })
            }
            put(sum, 72, &bytes)
            XCTAssertNil(try refusal(mended(bytes)), what)
            let results = try PointerResults(opening: file)
            XCTAssertEqual(PointerMapRig.fault { try results.check() }, .damaged, what)
            XCTAssertEqual(results.row(0) == nil, index == 0, what)
            XCTAssertEqual(results.rows(0..<count).count { $0 == nil }, index == 0 ? 1 : 0, what)
        }
    }

    func testTheFullCheckCanBeCancelledAtEachQuestion() throws {
        try Rig.write(Rig.paths(9000, depth: 1, seed: 33), to: file, try XCTUnwrap(map), depth: 1)
        let results = try PointerResults(opening: file)
        var asked = 0
        try results.check { asked += 1; return false }
        XCTAssertEqual(asked, 4)
        for step in 1...max(asked, 1) {
            var now = 0
            XCTAssertEqual(PointerMapRig.fault { try results.check { now += 1; return now == step } }, .cancelled)
        }
    }

    func testWhatIsNoFileOfFoundPaths() throws {
        let own = file.deletingLastPathComponent(), link = own.appendingPathComponent("link"), other = own.appendingPathComponent("a.map")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try PointerMapRig.write(PointerMapRig.pairs(20, seed: 34), to: other)
        for (url, wanted) in [(own.appendingPathComponent("none"), .missing), (own, .notAMap), (link, .notAMap),
                              (other, .notAMap)] as [(URL, PointerMapFault)] {
            XCTAssertEqual(PointerMapRig.fault { _ = try PointerResults(opening: url) }, wanted, url.lastPathComponent)
        }
        XCTAssertEqual(PointerMapRig.fault { _ = try PointerMap(opening: file) }, .notAMap, "nor are these a map")
    }

    /// With a mapping of the file itself this row would end the test program.
    func testOpenPathsAreReadAfterTheirFileWasCutOrDeleted() throws {
        let results = try PointerResults(opening: file), before = results.rows(0..<count)
        XCTAssertEqual(truncate(file.path, 0), 0)
        XCTAssertNil(PointerMapRig.fault { try results.check() }, "cut")
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(results.rows(0..<count) == before && before.count == count, "deleted")
    }
}
