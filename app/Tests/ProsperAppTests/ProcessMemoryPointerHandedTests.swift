import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import XCTest

/// #3613: a map and a list of paths that go from hand to hand as an open file without a name, and what is done with them in a later
/// start of the program. All programs are made up; all files are this test's own.
final class ProcessMemoryPointerHandedTests: XCTestCase {
    private lazy var folder = tempDir("handed")
    private lazy var room = PointerMapRoom(folder: folder.appendingPathComponent("room"))

    // MARK: Descriptors

    /// How many of this program's descriptors are such a file. Only files of this test are asked for, so others do not disturb it.
    private func held(_ isIt: (stat) -> Bool) -> Int {
        (0..<min(getdtablesize(), 10_240)).count { number in
            var info = stat()
            return fstat(number, &info) == 0 && isIt(info)
        }
    }

    private func nameless(_ size: Int) -> Int { held { $0.st_mode & S_IFMT == S_IFREG && $0.st_nlink == 0 && $0.st_size == off_t(size) } }

    /// Every close in order, and done.
    private func recorded() -> (calls: PointerMapCalls, closed: Shared<[Int32]>) {
        let closed = Shared<[Int32]>([])
        var calls = PointerMapCalls()
        calls.close = { number in
            closed.change { $0.append(number) }
            _ = Darwin.close(number)
        }
        return (calls, closed)
    }

    private func file(_ bytes: [UInt8]) throws -> URL {
        let file = folder.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: file)
        return file
    }

    /// Without the mark that keeps it from other programs: whoever takes it has to set that.
    private func opened(_ bytes: [UInt8], _ flags: Int32 = O_RDONLY, keepsName: Bool = false) throws -> Int32 {
        let file = try file(bytes), number = open(file.path, flags)
        if !keepsName { try FileManager.default.removeItem(at: file) }
        return number
    }

    /// As it goes over to another program: a number of its own.
    private func sent(_ handed: PointerHandedFile) -> Int32 { handed.use { fcntl($0, F_DUPFD_CLOEXEC, 0) } }

    private func fault(_ work: () throws -> Void) -> PointerHandFault? {
        do {
            try work()
            return nil
        } catch {
            XCTAssertTrue(error is PointerHandFault, "another kind of error")
            return error as? PointerHandFault
        }
    }

    // MARK: From hand to hand

    func testAHandedMapAnswersLikeTheFirst() throws {
        let pairs = SearchRig.some(400, seed: 3613), file = folder.appendingPathComponent("maps/a.map"), size: Int
        do {
            var first: PointerMap? = try SearchRig.map(pairs, file)
            size = try XCTUnwrap(first).size
            try FileManager.default.removeItem(at: file)
            XCTAssertEqual(nameless(size), 1, "the map keeps one")
            let handed = try XCTUnwrap(first).handed()
            XCTAssertEqual(handed.size, UInt64(size))
            handed.use { number in
                var info = stat()
                XCTAssertEqual(fstat(number, &info), 0)
                XCTAssertEqual(info.st_nlink, 0)
                XCTAssertEqual(fcntl(number, F_GETFL) & O_ACCMODE, O_RDONLY)
                XCTAssertEqual(fcntl(number, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
            }
            let second = try room.takeMap(sent(handed), size: handed.size, limit: handed.size)
            // And on from there: a clone of a clone, both without a name.
            let third = try room.takeMap(sent(try second.handed()), size: handed.size, limit: .max)
            XCTAssertEqual(nameless(size), 3, "one for each map, none of those that were sent")
            let one = try XCTUnwrap(first), all: ClosedRange<UInt64> = 0...UInt64.max
            for map in [second, third] {
                XCTAssertNil(PointerMapRig.fault { try map.check() })
                XCTAssertTrue(Array(map.pairs(pointingInto: all)) == Array(one.pairs(pointingInto: all)))
                XCTAssertTrue(map.libraries == one.libraries && map.regions == one.regions && map.made == one.made && map.mask == one.mask)
                XCTAssertTrue(map.isSame(as: one))
                XCTAssertEqual(map.programPath, "/Users/example/Secret")
                for target in SearchRig.targets(pairs, seed: 0) {
                    var ways: [[PointerPath]] = [[], []]
                    for (at, map) in [one, map].enumerated() {
                        try PointerSearch(map, from: PointerSearchBranch(address: target), settings: SearchRig.near).run { ways[at].append($0); return true }
                    }
                    XCTAssertTrue(ways.first == ways.last)
                }
            }
            // The first map goes, and what it handed on is still good.
            first = nil
            XCTAssertNoThrow(try room.takeMap(sent(handed), size: handed.size, limit: .max))
        }
        XCTAssertEqual(nameless(size), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [])
    }

    func testAHandedListAnswersLikeTheFirst() throws {
        let map = try PointerResultsRig.map(folder), file = folder.appendingPathComponent("a.paths"), size: Int
        try PointerResultsRig.write(PointerResultsRig.paths(301, depth: 5, seed: 3613), to: file, map)
        do {
            let first = try PointerResults(opening: file), handed = try first.handed()
            size = first.size
            let second = try room.takePaths(sent(handed), size: handed.size, limit: handed.size)
            XCTAssertNil(PointerMapRig.fault { try second.check() })
            XCTAssertEqual(second.count, 301)
            XCTAssertTrue(PointerResultsRig.told(second) == PointerResultsRig.told(first))
            XCTAssertTrue(second.target == first.target && second.libraries == first.libraries && second.starts == first.starts)
            XCTAssertEqual(nameless(size), 2)
        }
        XCTAssertEqual(nameless(size), 0)
    }

    /// A map, its twin and what was handed on share one descriptor. The last of them closes it.
    func testItIsClosedOnceWhoeverGoesLast() throws {
        let file = folder.appendingPathComponent("maps/a.map")
        _ = try SearchRig.map(SearchRig.tree([3, 3]), file)
        let (calls, closed) = recorded()
        var map: PointerMap? = try PointerMap(opening: file, calls: calls), twin = map?.twin()
        var handed: PointerHandedFile? = try twin?.handed()
        XCTAssertTrue(handed != nil)
        map = nil
        twin = nil
        XCTAssertEqual(closed.value.count, 0)
        XCTAssertTrue(handed.map { $0.use { fcntl($0, F_GETFD) } } ?? -1 >= 0)
        handed = nil
        XCTAssertEqual(closed.value.count, 1)
        XCTAssertTrue(map == nil && twin == nil && handed == nil)
    }

    func testWhatIsNotHandedOn() throws {
        let file = folder.appendingPathComponent("maps/a.map"), list = folder.appendingPathComponent("a.paths")
        let plain = try SearchRig.map(SearchRig.tree([3, 5]), file)
        try PointerResultsRig.write(PointerResultsRig.paths(33, depth: 5, seed: 1), to: list, try PointerResultsRig.map(folder))
        var copied = PointerMapCalls()
        copied.clone = { _, _ in errno = ENOTSUP; return -1 }
        XCTAssertEqual(nameless(plain.size), 1)
        let copy = try PointerMap(opening: file, calls: copied), paths = try PointerResults(opening: list, calls: copied)
        XCTAssertEqual(copy.count, plain.count)
        XCTAssertEqual(nameless(plain.size), 1, "a copy is open for writing, so it is closed")
        XCTAssertEqual(fault { _ = try copy.handed() }, .cannotHand)
        XCTAssertEqual(fault { _ = try paths.handed() }, .cannotHand)
        // What a person called a row stays here.
        let named = try SearchRig.map(SearchRig.tree([2, 2]), folder.appendingPathComponent("maps/b.map"), names: [.init(row: KeptID(number: 1), name: "Secret gold", address: SearchRig.heap)])
        XCTAssertEqual(fault { _ = try named.handed() }, .hasOwnNames)
        // #3614: what the tool says then.
        XCTAssertEqual(LabWork.handed { () throws(PointerHandFault) in try named.handed() }, .refused(.cannotHand))
        XCTAssertEqual(LabWork.handed { () throws(PointerHandFault) in try copy.handed() }, .refused(.cannotHand))
    }

    // MARK: What is not taken

    func testEachWrongFileIsRefusedAndClosed() throws {
        let place = folder.appendingPathComponent("maps/a.map"), list = folder.appendingPathComponent("a.paths")
        _ = try SearchRig.map(SearchRig.tree([5, 7]), place)
        try PointerResultsRig.write(PointerResultsRig.paths(77, depth: 5, seed: 2), to: list, try PointerResultsRig.map(folder))
        let map = [UInt8](try Data(contentsOf: place)), paths = [UInt8](try Data(contentsOf: list))
        let notAFolder = PointerMapRoom(folder: try file([1]))

        func look(_ what: String, _ wanted: PointerHandFault?, _ number: Int32, _ size: Int, limit: UInt64 = .max, in room: PointerMapRoom? = nil, isList: Bool,
                  _ change: (inout PointerMapCalls) -> Void = { _ in }) {
            var (calls, closed) = recorded(), info = stat()
            change(&calls)
            XCTAssertEqual(fstat(number, &info), 0, what)
            let room = room ?? self.room
            let got = fault {
                if isList { _ = try room.takePaths(number, size: UInt64(size), limit: limit, calls: calls) } else { _ = try room.takeMap(number, size: UInt64(size), limit: limit, calls: calls) }
            }
            XCTAssertEqual(got, wanted, what)
            XCTAssertEqual(closed.value.count { $0 == number }, 1, "\(what): closed once")
            XCTAssertEqual(Set(closed.value).count, closed.value.count, "\(what): nothing closed twice")
            XCTAssertEqual(held { $0.st_ino == info.st_ino && $0.st_dev == info.st_dev }, 0, "\(what): it is still open")
            if info.st_mode & S_IFMT == S_IFREG { XCTAssertEqual(nameless(size), 0, "\(what): a clone is still open") }
        }

        for (isList, good) in [(false, map), (true, paths)] {
            let size = good.count, other = isList ? map : paths
            look("good, just at the limit", nil, try opened(good), size, limit: UInt64(size), isList: isList)
            look("for writing too", .isWritable, try opened(good, O_RDWR), size, isList: isList)
            look("for writing only", .isWritable, try opened(good, O_WRONLY), size, isList: isList)
            look("with a name", .hasName, try opened(good, keepsName: true), size, isList: isList)
            look("somebody else's", .notOurs, try opened(good), size, isList: isList) { $0.user = { geteuid() &+ 1 } }
            var ends: [Int32] = [-1, -1]
            XCTAssertEqual(pipe(&ends), 0)
            if let first = ends.first, let last = ends.last {
                look("a pipe", .notAFile, first, 0, isList: isList)
                close(last)
            }
            look("a folder", .notAFile, open(folder.path, O_RDONLY), 0, isList: isList)
            look("cut", .file(.damaged), try opened(Array(good.dropLast(8))), size - 8, isList: isList)
            look("shorter than said", .otherSize, try opened(good), size + 1, isList: isList)
            look("longer than said", .otherSize, try opened(good), size - 1, isList: isList)
            look("over the limit", .tooLarge, try opened(good), size, limit: UInt64(size - 1), isList: isList)
            look("empty", .file(.notAMap), try opened([]), 0, isList: isList)
            look("of the other kind", .file(.notAMap), try opened(other), other.count, isList: isList)
            look("no clones here", .cannotClone, try opened(good), size, isList: isList) { $0.clone = { _, _ in errno = ENOTSUP; return -1 } }
            look("a clone that is cut", .file(.damaged), try opened(good), size, isList: isList) { calls in
                let clone = calls.clone
                calls.clone = { clone($0, $1) == 0 ? truncate($1, 300) : -1 }
            }
            look("no folder for it", .file(.folder), try opened(good), size, in: notAFolder, isList: isList)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [])

        // Nothing is open under it, so nothing is closed: the number may be somebody else's a moment later.
        let (calls, closed) = recorded()
        XCTAssertEqual(fault { _ = try room.takeMap(-1, size: 1, limit: 1, calls: calls) }, .cannotRead)
        XCTAssertEqual(closed.value, [])
    }

    func testItIsKeptFromOtherProgramsBeforeItIsCloned() throws {
        let place = folder.appendingPathComponent("maps/a.map"), marks = Shared<[Int32]>([])
        _ = try SearchRig.map(SearchRig.tree([2, 3]), place)
        let bytes = [UInt8](try Data(contentsOf: place)), number = try opened(bytes)
        XCTAssertEqual(fcntl(number, F_GETFD) & FD_CLOEXEC, 0)
        var calls = PointerMapCalls()
        let clone = calls.clone
        calls.clone = { from, to in
            marks.change { $0.append(fcntl(from, F_GETFD) & FD_CLOEXEC) }
            return clone(from, to)
        }
        XCTAssertNoThrow(try room.takeMap(number, size: UInt64(bytes.count), limit: .max, calls: calls))
        XCTAssertEqual(marks.value, [FD_CLOEXEC])
    }

    // MARK: A later start

    private static let object: UInt64 = 0x5000
    private static let signature: UInt64 = 0x1B << 48

    /// One start of the program: everything lies `by` further. One way holds in each start, one is right by chance in the first only.
    private func start(_ by: UInt64, more: [PointerPair] = [], _ libraries: [PointerMapLibrary]? = nil) throws -> (map: PointerMap, target: UInt64) {
        let heap = SearchRig.heap + by, program = SearchRig.program + by
        let pairs = SearchRig.pairs([(program + 0x50, heap + 0x1000), (heap + 0x1020, heap + Self.object), (program + 0x70, heap + (by == 0 ? Self.object : 0xF000))])
        let writer = try PointerMapWriter(file: folder.appendingPathComponent("maps/\(by).map"), mask: .max, limits: .init(memory: 8 << 20))
        try writer.add(pairs + more)
        try writer.finish(libraries: libraries ?? moved(by), regions: [.init(start: program, length: 0x1_0000, tag: .other, access: [.read, .write]),
                                                                     .init(start: heap, length: 0x10_0000, tag: .heap, access: [.read, .write])], names: [])
        return (try PointerMap(opening: folder.appendingPathComponent("maps/\(by).map")), heap + Self.object + 8)
    }

    private func moved(_ by: UInt64, without name: String? = nil, other: String? = nil, length: UInt64? = nil) -> [PointerMapLibrary] {
        SearchRig.libraries.filter { $0.entry.name != name }.map { one in
            PointerMapLibrary(entry: .init(name: one.entry.name, path: one.entry.path, start: one.entry.start + by, size: one.entry.size, isProgram: one.entry.isProgram),
                              uuid: one.entry.name == other ? UUID() : one.uuid, isApple: one.isApple,
                              segments: one.segments.map { .init(name: $0.name, start: $0.start + by, length: length ?? $0.length, access: $0.access) })
        }
    }

    private func job(_ one: (map: PointerMap, target: UInt64), _ comparison: PointerComparison? = nil) -> PointerPathsJob {
        let wish = MemoryPathsWish(target: one.target)
        return comparison.map { PointerPathsJob($0, wish, room: room) { 1 << 50 } } ?? PointerPathsJob(one.map, wish, room: room) { 1 << 50 }
    }

    /// The map of the earlier start comes as an open file, as it will.
    func testAJobKeepsOnlyWhatHoldsInBothStarts() throws {
        let one = try start(0), two = try start(0x100_0000), handed = try two.map.handed()
        let saved = PointerCompareMap(try room.takeMap(sent(handed), size: handed.size, limit: .max), address: two.target)
        let plain = try job(one).run { _ in XCTFail("asked") }, both = try job(one, try PointerComparison(one.map, with: [saved])).run { _ in XCTFail("asked") }
        XCTAssertEqual(plain.end, .done)
        XCTAssertEqual(both.end, .done)
        XCTAssertEqual(plain.held.results.rows(0..<10).compactMap { $0?.offsets }.sorted { $0.count < $1.count }, [[8], [0x20, 8]])
        XCTAssertEqual(both.held.results.rows(0..<10).compactMap { $0?.offsets }, [[0x20, 8]])
        XCTAssertEqual(plain.held.results.starts, 1)
        XCTAssertEqual(both.held.results.starts, 2)
    }

    func testAListIsFollowedWhereTheLibrariesLieNow() throws {
        let one = try start(0), handed = try job(one).run { _ in XCTFail("asked") }.held.results.handed()
        let results = try room.takePaths(sent(handed), size: handed.size, limit: .max)
        let by: UInt64 = 0x730_0000, heap = SearchRig.heap + by, program = SearchRig.program + by
        // Signed: the usual mask cuts that.
        let words = [program + 0x50: (heap + 0x1000) | Self.signature, heap + 0x1020: heap + Self.object, program + 0x70: heap + 0xF000]
        func now(_ libraries: [PointerMapLibrary]) throws -> [MemoryPath.Now] {
            let held = PointerPathsHeld(results, in: libraries)
            return try XCTUnwrap(try held.page(from: 0, count: 10, bytes: 1, room: 1 << 20) { at, count in
                count == 1 ? [7] : words[at].map { word in (0..<8).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } }
            }).rows.map(\.now)
        }
        XCTAssertTrue(try now(moved(by)) == [.at(heap + 0xF008, [7]), .at(heap + Self.object + 8, [7])])
        XCTAssertTrue(try now(moved(by).reversed()) == [.at(heap + 0xF008, [7]), .at(heap + Self.object + 8, [7])], "another order")
        for (what, libraries) in [("gone", moved(by, without: "Secret")), ("none", []), ("twice", moved(by) + moved(by)), ("empty", moved(by, length: 0))] {
            XCTAssertTrue(try now(libraries) == [.broken(step: 0), .broken(step: 0)], what)
        }
    }

    func testTheNumbersOfMissingAndChangedLibraries() throws {
        let one = try start(0), own = "libSecretOwn.dylib", system = "libSecretSystem.dylib"
        let gone = try start(0x100_0000, moved(0x100_0000, without: own)), both = try start(0x200_0000, moved(0x200_0000, without: own, other: system))
        func numbers(_ others: [(map: PointerMap, target: UInt64)]) throws -> [Int] {
            let comparison = try PointerComparison(one.map, with: others.map { PointerCompareMap($0.map, address: $0.target) })
            return [comparison.missing, comparison.changed]
        }
        XCTAssertEqual(try numbers([]), [0, 0])
        XCTAssertEqual(try numbers([gone]), [1, 0])
        XCTAssertEqual(try numbers([gone, both]), [1, 1], "each library once")
    }

    /// One place off eight in the searched map, so the other is read to its end, which has none.
    func testACancelEndsTheSlowQuestion() throws {
        let heap = SearchRig.heap + 0x100_0000
        let one = try start(0, more: [PointerPair(place: SearchRig.heap + 0x2004, value: SearchRig.heap)])
        let two = try start(0x100_0000, more: (0..<9000).map { PointerPair(place: heap + 0x2000 + $0 * 8, value: heap) })
        func ask(stopAt: Int) -> (fault: PointerCompareFault?, asked: Int) {
            var asked = 0
            do throws(PointerCompareFault) {
                _ = try PointerComparison(one.map, with: [PointerCompareMap(two.map, address: two.target)], isCancelled: { asked += 1; return asked == stopAt })
            } catch { return (error, asked) }
            return (nil, asked)
        }
        let whole = ask(stopAt: 0)
        XCTAssertEqual(whole.fault, .otherStep(0))
        XCTAssertEqual(whole.asked, 4, "once in the first, three times in the second")
        for step in 1...4 {
            let stopped = ask(stopAt: step)
            XCTAssertEqual(stopped.fault, .cancelled)
            XCTAssertEqual(stopped.asked, step, "it goes on after a stop")
        }
    }
}
