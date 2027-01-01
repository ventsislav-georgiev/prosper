import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3478: the search for paths in the memory tool: beside other long jobs, at its limits, its pages, its file and its end. The program is
/// made up, but in the last row.
final class ProcessMemoryPointerPathsToolTests: XCTestCase {
    static let heap = MapMakerRig.heap, page = MapMakerRig.page, data = MapMakerRig.program + page
    static let target = heap + 0x10000

    /// Paths of one to four steps to `target`, in the order they are shown in.
    static let known: [(distance: UInt64, offsets: [Int64])] = [
        (page + 0x20, [8]), (page + 0x40, [0x40]), (page + 0x28, [0x10, 0]), (page + 0x30, [0x18, 0x20, 0x10]), (page + 0x38, [8, 8, 8, 0x18]),
    ]
    static let pointers: [UInt64: UInt64] = [
        data + 0x20: target - 8, data + 0x40: target - 0x40,
        data + 0x28: heap + 0x1000, heap + 0x1010: target,
        data + 0x30: heap + 0x3000, heap + 0x3018: heap + 0x5000, heap + 0x5020: target - 0x10,
        data + 0x38: heap + 0x7000, heap + 0x7008: heap + 0x9000, heap + 0x9008: heap + 0xB000, heap + 0xB008: target - 0x18,
    ]
    /// The start of a file for this processor with signed pointers: two segments, no code.
    private static let head: [(UInt64, UInt64)] = {
        func name(_ text: String) -> UInt64 { text.utf8.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        func segment(_ title: String, _ start: UInt64, _ size: UInt64, _ rights: UInt64) -> [UInt64] { [0x19 | 72 << 32, name(title), 0, start, size, 0, size, rights | rights << 32, 0] }
        let program = MapMakerRig.program
        let words: [UInt64] = [0x0100_000C_FEED_FACF, 2 | 2 << 32, 2 | 144 << 32, 0] + segment("__TEXT", program, page, 5) + segment("__DATA", data, 2 * page, 3)
        return words.enumerated().map { (program + UInt64($0.offset) * 8, $0.element) }
    }()

    /// Also for ProcessMemoryToolStartsTests.
    final class Rig {
        let program: MapMakerRig
        let folder: URL, work: LabWork
        /// What the program holds now, which the map does not know.
        let live = Shared(pointers), lost = Shared<Set<UInt64>>([]), free = Shared<UInt64>(1 << 50)
        let stop = ReadStop(), source: PointerMapJob.Source
        /// #3628: what the last end of a search said of it. `next` takes it out, so a row that is not about it needs not say it.
        let restAt = Shared<UInt16?>(nil)
        private let scanHolds = Shared(false)
        private let told = Shared<[LabNews?]>([]), isTold = DispatchSemaphore(value: 0)

        /// `more`: pointers beside the known ones; `also`: other loaded files.
        init(_ folder: URL, limits: PointerResultsWriter.Limits = .init(), more: [(UInt64, UInt64)] = [], also: [ProgramModuleFound] = []) throws {
            self.folder = folder
            program = MapMakerRig(words: head + pointers.map { ($0.key, $0.value) } + more)
            let regions = program.regions
            source = PointerMapJob.Source(memory: program.target, map: { _ in MachMap(regions: regions, isWhole: true) },
                                          files: { ProgramModuleReader.List(stamp: 1, cache: nil, files: [ProgramModuleFound(path: "/Users/example/Secret", header: MapMakerRig.program, isMain: true)] + also) },
                                          stamp: { 1 })
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: 0x10000, size: 0x4000)
            calls.identity = { _ in one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { [scanHolds, stop, live, lost] _, address, buffer in
                let words = live.value, bad = lost.value, last = address + UInt64(buffer.count)
                guard !bad.contains(where: { $0 < last && $0 + 8 > address }) else { return (KERN_INVALID_ADDRESS, 0) }
                if scanHolds.change({ defer { $0 = false }; return $0 }) { stop.hold() }
                for index in buffer.indices {
                    let at = address + UInt64(index)
                    buffer[index] = address < 0x20000 ? 5 : UInt8(truncatingIfNeeded: (words[at / 8 * 8] ?? 0) >> (at % 8 * 8))
                }
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            work = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: folder, workers: 1, freeSpace: { [free] in free.value }), mapSource: source, pathLimits: limits) { [told, isTold] news in
                told.change { $0.append(news) }
                isTold.signal()
            }
        }

        var room: URL { folder.appendingPathComponent("paths") }
        func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: room.path)) ?? [] }
        func next() -> LabNews? {
            XCTAssertEqual(isTold.wait(timeout: .now() + 60), .success)
            let news = told.change { $0.isEmpty ? nil : $0.removeFirst() }
            guard case .pathsFound(let found)? = news else { return news }
            restAt.value = found.restAt
            return .pathsFound(found.withoutRest)
        }
        func makeMap(_ wish: MemoryMapWish = MemoryMapWish()) throws {
            XCTAssertEqual(try work.answer(.mapStart(wish)), .started)
            guard case .mapMade? = next() else { return XCTFail("no map") }
        }
        func holdScan() { scanHolds.value = true }
        func page(_ from: UInt64 = 0, _ count: UInt16 = 1000, bytes: UInt8 = 4) throws -> MemoryPathsPage? {
            guard case .paths(let page) = try work.answer(.paths(from: from, count: count, bytes: bytes)) else { return nil }
            return page
        }
    }

    private static let search = LabCall.scanStart(LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US"), step: 0, .usual)
    /// #3600: after a refusal, which has used the number.
    private static let search2 = LabCall.scanStart(LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US"), step: 0, .usual, set: 2)
    static func wish(_ most: Int = 1_000_000) -> MemoryPathsWish { MemoryPathsWish(target: target, settings: SearchRig.settings { $0.mostPaths = most }) }
    static func asks(_ number: UInt32, _ limit: UInt64) -> LabNews { .pathsAsk(MemoryPathsAsk(number: number, why: .paths, limit: limit, paths: limit)) }
    static func found(_ count: UInt64, _ end: MemoryPathsFound.End) -> LabNews { .pathsFound(MemoryPathsFound(count: count, end: end)) }

    private func rights(_ path: URL) -> mode_t? {
        var info = stat()
        return lstat(path.path, &info) == 0 ? info.st_mode & 0o777 : nil
    }

    // MARK: what is found, and its pages

    func testKnownPathsAreFoundInOrderAndFollowed() throws {
        let rig = try Rig(tempDir())
        rig.live.change { $0[Self.target] = 0x1122_3344_5566_7788 }
        try rig.makeMap()
        let map = try XCTUnwrap(rig.work.map.made)
        XCTAssertEqual(try rig.page(), MemoryPathsPage(count: 0, libraries: [], rows: []), "none was searched for")
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish())), .started)
        XCTAssertEqual(rig.next(), Self.found(5, .done))
        let page = try XCTUnwrap(try rig.page())
        XCTAssertEqual(page.count, 5)
        XCTAssertTrue(page.libraries == [MemoryPathsLibrary(name: "Secret", isProgram: true)])
        XCTAssertEqual(page.rows.map(\.distance), Self.known.map(\.distance))
        XCTAssertEqual(page.rows.map(\.offsets), Self.known.map(\.offsets))
        XCTAssertTrue(page.rows.allSatisfy { $0.now == .at(Self.target, [0x88, 0x77, 0x66, 0x55]) })
        XCTAssertEqual(rig.names(), [], "nobody finds the file")
        XCTAssertEqual(rights(rig.room), 0o700)

        // Not the first ones again, and none behind the last.
        let middle = try XCTUnwrap(try rig.page(1, 2))
        XCTAssertEqual(middle.count, 5)
        XCTAssertEqual(middle.rows.map(\.offsets), Array(Self.known.map(\.offsets)[1...2]))
        for from in [5, 6, .max] as [UInt64] { XCTAssertTrue(try rig.page(from) == MemoryPathsPage(count: 5, libraries: [], rows: []), "\(from)") }

        // Now, not as the map has it: signed, another place, one that is gone, and an end that cannot be read.
        XCTAssertNotEqual(map.mask, .max)
        rig.live.change {
            $0[Self.data + 0x20] = (Self.target - 8) | 0x1B << 48
            $0[Self.data + 0x40] = Self.heap + 0x2000
            $0[Self.data + 0x28] = .max
            $0[Self.heap + 0x2040] = 9
        }
        rig.lost.value = [Self.heap + 0x3018]
        let now = try XCTUnwrap(try rig.page()).rows.map(\.now)
        XCTAssertTrue(now.first == .at(Self.target, [0x88, 0x77, 0x66, 0x55]), "without its signature")
        XCTAssertTrue(now.dropFirst().first == .at(Self.heap + 0x2040, [9, 0, 0, 0]))
        XCTAssertTrue(now.dropFirst(3).first == .broken(step: 2))
        rig.lost.value = [Self.target]
        XCTAssertTrue(try XCTUnwrap(try rig.page(0, 1)).rows.first?.now == .at(Self.target, nil))
        rig.lost.value = [Self.data + 0x20]
        XCTAssertTrue(try XCTUnwrap(try rig.page(0, 1)).rows.first?.now == .broken(step: 1))
    }

    /// #3613: the map the tool makes can be handed on, as no name a person gave a row is in it, nor in the list of paths.
    func testWhatTheToolHandsOnHoldsNoName() throws {
        let rig = try Rig(tempDir())
        try rig.makeMap()
        let map = try XCTUnwrap(rig.work.map.made)
        XCTAssertEqual(map.names.count, 0)
        XCTAssertEqual(try map.handed().size, UInt64(map.size))
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish())), .started)
        XCTAssertEqual(rig.next(), Self.found(5, .done))
        let results = try XCTUnwrap(rig.work.paths.found).results
        XCTAssertEqual(try results.handed().size, UInt64(results.size))
    }

    /// #3614: the map and the list that are there, each as an open file; why not, when there is none or one is being made. Both stay.
    func testTheToolHandsOverTheMapAndTheListThatAreThere() throws {
        let rig = try Rig(tempDir()), inside = Self.heap + 0x1000
        func handed(_ call: LabCall) throws -> LabHanded? { if case .handed(let handed) = try rig.work.answer(call) { handed } else { nil } }
        XCTAssertEqual(try rig.work.answer(.handMap(inside)), .refused(.noMap))
        XCTAssertEqual(try rig.work.answer(.handPaths), .refused(.noPaths))

        let stop = ReadStop(), holds = Shared(true)
        rig.program.target.onRead = { _ in if holds.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .started)
        XCTAssertTrue(stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.handMap(inside)), .refused(.mapRuns))
        stop.letGo()
        guard case .mapMade? = rig.next() else { return XCTFail("no map") }

        let map = try XCTUnwrap(rig.work.map.made), first = try XCTUnwrap(try handed(.handMap(inside)))
        XCTAssertEqual(first.size, UInt64(map.size))
        XCTAssertTrue(first.isRight)
        XCTAssertEqual(try rig.work.answer(.handMap(0x10)), .refused(.notInMap))
        XCTAssertEqual(try rig.work.answer(.handMap(.max)), .refused(.notInMap))
        XCTAssertTrue(rig.work.map.made === map, "it stays")
        XCTAssertEqual(try rig.work.answer(.handPaths), .refused(.noPaths))

        // It stands at a limit: still one that runs.
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish(2))), .started)
        XCTAssertEqual(rig.next(), Self.asks(1, 2))
        XCTAssertEqual(try rig.work.answer(.handPaths), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        guard case .pathsFound? = rig.next() else { return XCTFail("no paths") }
        let found = try XCTUnwrap(rig.work.paths.found), list = try XCTUnwrap(try handed(.handPaths))
        XCTAssertEqual(list.size, UInt64(found.results.size))
        XCTAssertTrue(list.isRight)
        XCTAssertTrue(rig.work.paths.found === found)
        rig.work.clear()
        XCTAssertTrue(first.isRight && list.isRight, "whoever has the file has it also when the tool closes the program")
        XCTAssertEqual(try rig.work.answer(.handMap(inside)), .refused(.noMap))
    }

    /// The path with fewer steps, then the smaller sum, but the program's own always first.
    func testTheProgramsOwnComeFirst() throws {
        let folder = tempDir(), goal = SearchRig.heap + 0x100
        let map = try SearchRig.map(SearchRig.pairs([(SearchRig.own + 0x50, goal), (SearchRig.program + 0x50, SearchRig.heap + 0x5000), (SearchRig.program + 0x58, goal - 24),
                                                     (SearchRig.program + 0x60, goal - 16), (SearchRig.heap + 0x5000, goal)]), folder.appendingPathComponent("maps/a.map"))
        let job = PointerPathsJob(map, MemoryPathsWish(target: goal), room: PointerMapRoom(folder: folder.appendingPathComponent("paths")), freeSpace: { 1 << 50 })
        let held = try job.run { _ in XCTFail("asked") }.held
        let page = try XCTUnwrap(try held.page(from: 0, count: 1000, bytes: 1, room: 1 << 20) { _, _ in nil })
        XCTAssertEqual(page.rows.map(\.offsets), [[16], [24], [0, 0], [0]])
        XCTAssertEqual(page.rows.compactMap { page.libraries.indices.contains($0.library) ? page.libraries[$0.library].name : nil }, ["Secret", "Secret", "Secret", "libSecretOwn.dylib"])
        XCTAssertTrue(page.rows.allSatisfy { $0.now == .broken(step: 1) }, "nothing can be read")
        // As many whole rows as there is room for, and always one.
        XCTAssertEqual(try held.page(from: 1, count: 1000, bytes: 1, room: 0) { _, _ in nil }?.rows.map(\.offsets), [[24]])
        // In a program without these libraries nobody knows where one starts.
        let other = PointerPathsHeld(held.results, try PointerResultsRig.map(tempDir(), []))
        XCTAssertTrue(try XCTUnwrap(try other.page(from: 0, count: 1, bytes: 1, room: 1 << 20) { _, _ in [0] }).rows.first?.now == .broken(step: 0))
    }

    /// In the order of `key`; the time is told for the report, no row hangs on it.
    func testTheOrderOfManyPaths() throws {
        let folder = tempDir(), map = try PointerResultsRig.map(folder), file = folder.appendingPathComponent("many.paths")
        try PointerResultsRig.write(PointerResultsRig.paths(100_000, depth: 5, seed: 3478), to: file, map)
        let results = try PointerResults(opening: file), from = DispatchTime.now().uptimeNanoseconds
        let held = PointerPathsHeld(results, map)
        print("#3478: the order of 100000 paths took \(Double(DispatchTime.now().uptimeNanoseconds - from) / 1e9) s")
        var last: (Int, Int, Double) = (0, 0, 0), wrong = 0, seen = 0
        while seen < held.count, let page = try held.page(from: seen, count: 1000, bytes: 1, room: 1 << 20, read: { _, _ in nil }), !page.rows.isEmpty {
            for row in page.rows where page.libraries.indices.contains(row.library) {
                let next = (page.libraries[row.library].isProgram ? 0 : 1, row.offsets.count, row.offsets.reduce(0.0) { $0 + Double($1.magnitude) })
                // Sums above 2^59 count as one, and a Double is not exact there.
                if (next.0, next.1) < (last.0, last.1) || (next.0, next.1) == (last.0, last.1) && next.2 < last.2 && next.2 < 1e17 { wrong += 1 }
                last = next
            }
            seen += page.rows.count
        }
        XCTAssertEqual(seen, 100_000)
        XCTAssertEqual(wrong, 0)
    }

    // MARK: one long job at a time

    func testOneLongJobAtATime() throws {
        let rig = try Rig(tempDir()), start = LabCall.pathsStart(Self.wish(1))
        XCTAssertEqual(try rig.work.answer(start), .refused(.noMap))
        let isHeld = Shared(true)
        rig.program.target.onRead = { [stop = rig.stop] _ in if isHeld.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(start), .refused(.mapRuns))
        rig.stop.letGo()
        guard case .mapMade? = rig.next() else { return XCTFail("no map") }

        // At its limit it still runs.
        XCTAssertEqual(try rig.work.answer(start), .started)
        XCTAssertEqual(rig.next(), Self.asks(1, 1))
        XCTAssertTrue(rig.work.telling == nil, "nothing new until the answer")
        XCTAssertEqual(try rig.work.answer(start), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(Self.search), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(.scanNext(LabRule(.changed, .int32, locale: "en_US"))), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(.readMany([LabPiece(address: 0x10000, count: 2)])), .pieces([[5, 5]]), "calls are answered meanwhile")
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        XCTAssertEqual(rig.next(), Self.found(1, .paths))

        rig.holdScan()
        XCTAssertEqual(try rig.work.answer(Self.search2), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(start), .refused(.alreadyScanning))
        rig.stop.letGo()
        guard case .scanDone? = rig.next() else { return XCTFail("no search") }

        // Refused by the tool itself, whoever asks. A refusal takes nothing away, nor does a new map.
        var wrong = Self.wish()
        wrong.settings.depth = 11
        for wish in [wrong, Self.wish(MemoryPathsWish.mostPaths + 1), Self.wish(0)] { XCTAssertEqual(try rig.work.answer(.pathsStart(wish)), .refused(.badPaths)) }
        try rig.makeMap()
        XCTAssertEqual(try rig.page()?.rows.count, 1)
    }

    // MARK: the limits

    func testItAsksAtEachLimitAndGoesOnFromThere() throws {
        let rig = try Rig(tempDir())
        try rig.makeMap()
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish(1))), .started)
        for (number, limit) in [(1, 1), (2, 2), (3, 4)] as [(UInt32, UInt64)] {
            XCTAssertEqual(rig.next(), Self.asks(number, limit))
            for wrong in [0, number - 1, number + 1] { XCTAssertEqual(try rig.work.answer(.pathsAnswer(wrong, goOn: false)), .refused(.noLimit), "another question") }
            let left = rig.names()
            XCTAssertEqual(left.count, 1)
            XCTAssertEqual(left.first.flatMap { rights(rig.room.appendingPathComponent($0)) }, 0o600)
            XCTAssertEqual(try rig.work.answer(.pathsAnswer(number, goOn: true)), .heard)
        }
        XCTAssertEqual(rig.next(), Self.found(5, .done))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Self.known.map(\.offsets))
        XCTAssertEqual(rig.work.paths.found?.results.settings.mostPaths, 8)
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(3, goOn: true)), .refused(.noLimit), "it is over")

        // Just as many as it may: nothing is left to ask about.
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish(5))), .started)
        XCTAssertEqual(rig.next(), Self.found(5, .done))

        // Enough, and a cancel is the same.
        for isCancel in [false, true] {
            XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish(2))), .started)
            XCTAssertEqual(rig.next(), Self.asks(1, 2))
            if isCancel { rig.work.cancel() } else { XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard) }
            XCTAssertEqual(rig.next(), Self.found(2, .paths))
            XCTAssertEqual(try rig.page()?.rows.count, 2, "what was found stays")
            XCTAssertEqual(rig.names(), [])
        }
    }

    private static func all(_ results: PointerResults, _ map: PointerMap) -> [PointerPath] {
        let match = results.match(map)
        return (0..<results.count).compactMap { results.row($0).flatMap(match.path) }
    }

    /// More than the crew's queue takes, so its workers wait too.
    func testAsMuchAsThePlainSearchFindsWhateverTheLimitWas() throws {
        let folder = tempDir(), map = try SearchRig.map(SearchRig.tree([40, 40, 4]), folder.appendingPathComponent("maps/a.map")), room = PointerMapRoom(folder: folder.appendingPathComponent("paths"))
        var wish = MemoryPathsWish(target: SearchRig.heap + 8), plain = Set<PointerPath>()
        wish.settings.depth = 3
        try PointerSearch(map, from: PointerSearchBranch(address: wish.target), settings: wish.settings).run { plain.insert($0); return true }
        XCTAssertEqual(plain.count, 6400)
        wish.settings.mostPaths = 1000
        // How often the disk was asked for; from the 15th time on it is full until somebody makes room. Each block asks again.
        let asks = Shared(0), isFull = Shared(false)
        for (limits, want) in [(PointerResultsWriter.Limits(), [MemoryPathsAsk.Why.paths, .paths, .paths]), (.init(file: 100_000), [.paths, .paths, .size, .paths, .size]), (.init(file: 1 << 40, free: 1000), [.paths, .freeSpace, .freeSpace, .paths, .paths])] {
            let asked = Shared<[MemoryPathsAsk]>([]), job = PointerPathsJob(map, wish, room: room, limits: limits) { asks.change({ $0 += 1; return $0 }) >= 15 && isFull.value ? 1000 : 1 << 50 }
            job.block = 1 << 12
            (asks.value, isFull.value) = (0, limits.free == 1000)
            let done = try job.run { ask in
                asked.change { $0.append(ask) }
                // Twice: nobody made room at first.
                if asked.value.count(where: { $0.why == .freeSpace }) == 2 { isFull.value = false }
                XCTAssertTrue(ask.fits)
                XCTAssertTrue(job.answer(ask.number, goOn: true))
            }
            XCTAssertEqual(done.end, .done)
            XCTAssertEqual(asked.value.map(\.number), (1...UInt32(max(asked.value.count, 1))).map { $0 })
            XCTAssertEqual(asked.value.map(\.why), want, "\(asked.value)")
            XCTAssertEqual(asked.value.filter { $0.why == .size }.map(\.limit), Array([100_000, 200_000].prefix(want.count { $0 == .size })))
            let paths = Self.all(done.held.results, map)
            XCTAssertEqual(paths.count, 6400, "none twice")
            XCTAssertEqual(Set(paths), plain)
        }
    }

    func testACancelInTheMiddleKeepsWhatWasFound() throws {
        let folder = tempDir(), map = try SearchRig.map(SearchRig.tree([40, 40, 4]), folder.appendingPathComponent("maps/a.map")), stop = ReadStop(), isHeld = Shared(false)
        let room = PointerMapRoom(folder: folder.appendingPathComponent("paths"))
        var wish = MemoryPathsWish(target: SearchRig.heap + 8)
        (wish.settings.depth, wish.settings.mostPaths) = (3, 1)
        let job = PointerPathsJob(map, wish, room: room) {
            if isHeld.change({ defer { $0 = false }; return $0 }) { stop.hold() }
            return 1 << 50
        }
        let ended = expectation(description: "ended"), done = Shared<(Int, MemoryPathsFound.End)?>(nil)
        DispatchQueue.global().async {
            // The disk is asked for anew behind the question: there it stands in the middle of its work.
            let made = try? job.run { ask in
                isHeld.value = true
                _ = job.answer(ask.number, goOn: true)
            }
            done.value = made.map { ($0.held.count, $0.end) }
            ended.fulfill()
        }
        XCTAssertTrue(stop.waitUntilHeld())
        XCTAssertFalse(job.isWaiting)
        job.cancel()
        stop.letGo()
        wait(for: [ended], timeout: 120)
        let (count, end) = try XCTUnwrap(done.value)
        XCTAssertEqual(end, .paths, "it had come to a limit again, and is not asked about it any more")
        XCTAssertEqual(count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [])
        // Before its start: an end without paths, and no file.
        let early = PointerPathsJob(map, MemoryPathsWish(target: SearchRig.heap + 8), room: room) { 1 << 50 }
        early.cancel()
        let none = try early.run { _ in XCTFail("asked") }
        XCTAssertEqual(none.end, .cancelled)
        let gone = PointerPathsJob(map, MemoryPathsWish(target: SearchRig.heap + 8), room: room) { 1 << 50 }
        gone.discard()
        XCTAssertThrowsError(try gone.run { _ in XCTFail("asked") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [])
    }

    /// The writer that was full goes on, and its file is the one of a writer with more room from the start, byte for byte.
    func testTheFileIsTheSameAsWithoutThePause() throws {
        let folder = tempDir(), map = try PointerResultsRig.map(folder), paths = PointerResultsRig.paths(500, depth: 5, seed: 78)
        func bytes(_ file: UInt64, isFull: Bool, _ name: String, most: Int, raise: Bool) throws -> (Data, PointerResultsWriter.Lack?) {
            let file = PointerResultsWriter.Limits(file: file, free: 0), place = folder.appendingPathComponent(name), room = Shared(isFull), asks = Shared(0)
            var settings = PointerResultsRig.settings(5), calls = PointerMapCalls()
            settings.mostPaths = most
            calls.free = { _ in asks.change({ $0 += 1; return $0 }) >= 4 && room.value ? 0 : 1 << 40 }
            let writer = try PointerResultsWriter(file: place, map: map, target: PointerResultsRig.target, settings: settings, limits: file, block: 1 << 12, calls: calls)
            let isWhole = try writer.add(paths), lack = writer.lack, first = writer.count
            XCTAssertEqual(isWhole, !raise)
            if raise {
                XCTAssertTrue(first > 0 && first < paths.count)
                room.value = false
                try writer.goOn(limits: .init(file: 1 << 30, free: 0), mostPaths: 4000)
                XCTAssertTrue(writer.lack == nil)
                XCTAssertTrue(try writer.add(Array(paths.dropFirst(first))))
            }
            try writer.finish(.done)
            return (try Data(contentsOf: place), lack)
        }
        let whole = try bytes(1 << 30, isFull: false, "a", most: 4000, raise: false)
        let small = try bytes(12_000, isFull: false, "b", most: 1000, raise: true), full = try bytes(1 << 30, isFull: true, "c", most: 1000, raise: true)
        XCTAssertTrue(whole.1 == nil && small.1 == .file && full.1 == .free)
        XCTAssertTrue(whole.0 == small.0)
        XCTAssertTrue(whole.0 == full.0)
    }

    func testNoRoomAtAllIsTold() throws {
        let rig = try Rig(tempDir())
        try rig.makeMap()
        rig.free.value = 0
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish())), .started)
        XCTAssertEqual(rig.next(), .pathsStopped(.freeSpace, limit: PointerResultsWriter.Limits().free))
        XCTAssertEqual(rig.names(), [])
        XCTAssertFalse(rig.work.paths.isRunning)
        XCTAssertTrue(rig.work.map.made != nil)
    }

    // MARK: its end

    func testWithTheProgramThePathsGo() throws {
        let rig = try Rig(tempDir()), isOver = expectation(description: "over")
        try rig.makeMap()
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish())), .started)
        XCTAssertEqual(rig.next(), Self.found(5, .done))
        XCTAssertEqual(try rig.work.answer(.pathsStart(Self.wish(1))), .started)
        XCTAssertEqual(rig.next(), Self.asks(1, 1))
        XCTAssertTrue(rig.work.paths.found == nil, "those before it are gone")
        XCTAssertEqual(rig.names().count, 1)
        rig.work.clear()
        rig.work.paths.whenOver(within: 60, on: .global()) { isOver.fulfill() }
        wait(for: [isOver], timeout: 120)
        XCTAssertTrue(rig.work.paths.found == nil && !rig.work.paths.isRunning)
        XCTAssertEqual(rig.names(), [])
    }

    func testAFileThatACrashLeftGoesAtTheNextStart() throws {
        let folder = tempDir(), room = LabPaths.room(ScanSettings(folder: folder)), left = room.newFile(), other = room.folder.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: room.folder, withIntermediateDirectories: true)
        for file in [left, other] { try Data("x".utf8).write(to: file) }
        var system = LabToolRig.system()
        system.date = { Date(timeIntervalSinceNow: 120) }
        let rig = try LabToolRig(system, asker: nil, folder: folder)
        XCTAssertEqual(try rig.next(), .ask)
        XCTAssertTrue(rig.waitFor { (try? FileManager.default.contentsOfDirectory(atPath: room.folder.path)) == ["other"] })
    }

    // MARK: over the pipe

    private func server(_ made: Rig, _ practice: PracticeRig) throws -> LabToolRig {
        let port = try practice.readPort(), source = made.source
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let now = facts
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in now }
        system.mapSource = { _ in source }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: made.folder, progress: 0, limits: { $0.leave = 60 })
        try rig.open(LabTarget(pid: now.pid, unique: now.unique, version: now.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened? = try rig.next() else { throw MemoryPracticeTests.Trouble(description: "not opened") }
        return rig
    }

    /// The next word but how far something is.
    private func word(_ rig: LabToolRig) throws -> LabMessage? {
        while true {
            switch try rig.next() {
            case .news(.mapProgress)?, .news(.pathsProgress)?: continue
            case let other: return other
            }
        }
    }

    func testTheToolAsksHearsAndEndsInTheMiddle() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let made = try Rig(tempDir()), rig = try server(made, practice)
        rig.say(.call(1, .mapStart(MemoryMapWish())))
        XCTAssertEqual(try word(rig), .reply(1, .started))
        guard case .news(.mapMade)? = try word(rig) else { return XCTFail("no map") }
        rig.say(.call(2, .pathsStart(Self.wish(1))))
        // A short search may be faster than its answer.
        let two = [try word(rig), try word(rig)]
        XCTAssertTrue(two.contains(.reply(2, .started)) && two.contains(.news(Self.asks(1, 1))), "\(two)")
        rig.say(.call(3, .pathsAnswer(1, goOn: true)))
        let more = [try word(rig), try word(rig)]
        XCTAssertTrue(more.contains(.reply(3, .heard)) && more.contains(.news(Self.asks(2, 2))), "\(more)")
        rig.say(.cancel())
        guard case .news(.pathsFound(let found))? = try word(rig) else { return XCTFail("no end") }
        XCTAssertEqual(.pathsFound(found.withoutRest), Self.found(2, .paths))
        XCTAssertTrue(found.restAt != nil, "#3628: it can go on")
        rig.say(.call(4, .paths(from: 1, count: 5, bytes: 1)))
        guard case .reply(4, .paths(let page))? = try word(rig) else { return XCTFail("no page") }
        XCTAssertEqual(page.rows.count, 1)

        rig.say(.call(5, .pathsStart(Self.wish(1))))
        let last = [try word(rig), try word(rig)]
        XCTAssertTrue(last.contains(.news(Self.asks(1, 1))), "\(last)")
        XCTAssertEqual(made.names().count, 1)
        rig.say(.stop)
        XCTAssertEqual(try word(rig), .stopped)
        XCTAssertEqual(rig.ended(), .done)
        XCTAssertEqual(made.names(), [])
    }

    func testNumbersThatContradictEachOtherAreRefused() {
        let library = MemoryPathsLibrary(name: "a", isProgram: true), most = UInt64(MemoryPathsWish.mostPaths)
        func page(_ row: MemoryPath) -> LabMessage { .reply(1, .paths(MemoryPathsPage(count: 1, libraries: [library], rows: [row]))) }
        func row(_ library: Int = 0, _ offsets: [Int64] = [1], _ now: MemoryPath.Now = .at(1, [1])) -> MemoryPath { MemoryPath(library: library, distance: 1, offsets: offsets, now: now) }
        func said(_ message: LabMessage) throws -> LabMessage? {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(LabWire.frame(message))
            return try decoder.next()
        }
        XCTAssertEqual(try said(page(row())), page(row()))
        var many = Self.wish()
        many.settings.lastOffsets = [Int64](repeating: 1, count: 11)
        let wrong: [LabMessage] = [page(row(1)), page(row(0, [])), page(row(0, [Int64](repeating: 1, count: 11))), page(row(0, [1], .broken(step: 2))), page(row(0, [1], .at(1, [UInt8](repeating: 1, count: 65)))),
                                   .reply(1, .paths(MemoryPathsPage(count: Int(most) + 1, libraries: [], rows: []))),
                                   .news(.pathsProgress(MemoryPathsProgress(addresses: 1, paths: 1, share: 1001))), .news(.pathsProgress(MemoryPathsProgress(addresses: 1, paths: most + 1, share: 1))),
                                   .news(.pathsAsk(MemoryPathsAsk(number: 0, why: .size, limit: 1, paths: 1))), .news(.pathsAsk(MemoryPathsAsk(number: 1, why: .paths, limit: 1, paths: 2))),
                                   .news(.pathsFound(MemoryPathsFound(count: most + 1, end: .done))), .call(1, .pathsStart(many)), .call(1, .paths(from: 0, count: 0, bytes: 1)),
                                   .call(1, .paths(from: 0, count: 1001, bytes: 1)), .call(1, .paths(from: 0, count: 1, bytes: 0)), .call(1, .paths(from: 0, count: 1, bytes: 65))]
        for message in wrong {
            XCTAssertThrowsError(try said(message), "\(message)") { XCTAssertEqual($0 as? StageDecoder.Problem, .payload) }
        }
    }

    func testEachWordForAPerson() {
        let locale = Locale(identifier: "en_US")
        let asks = MemoryPathsAsk.Why.allCases.map { MemoryPathsAsk(number: 1, why: $0, limit: 20 << 30, paths: 1234).words(locale: locale) }
        XCTAssertEqual(Set(asks).count, 3)
        for text in asks { XCTAssertTrue(text.hasSuffix("1,234 paths found so far."), text) }
        XCTAssertEqual(Set(MemoryPathsStop.allCases.map { $0.words(limit: 5, locale: locale) }).count, MemoryPathsStop.allCases.count)
    }

    // MARK: a real program

    func testThePathInAStartedProgramIsFoundAndFollowed() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        let reader = try rig.reader(), at = try rig.addresses(), base = try XCTUnwrap(at["base"]), chain = try XCTUnwrap(at["chain"])
        let middle = try reader.bytes(base, 8).withUnsafeBytes { try XCTUnwrap($0.count == 8 ? $0.loadUnaligned(as: UInt64.self) : nil) }
        var source = PointerMapJob.Source(reader), settings = MemoryMapWish().settings
        let all = source.map
        // Without the large empty rooms the system sets aside for small pieces: this build is slow.
        source.map = { filter throws(ReadFault) in
            let map = try all(filter)
            return MachMap(regions: map.regions.filter { one in one.memory.size < 32 << 20 || [base, middle, chain].contains { $0 >= one.memory.start && $0 - one.memory.start < one.memory.size } }, isWhole: map.isWhole)
        }
        settings.freeSpace = { 1 << 50 }
        let folder = tempDir(), map = try PointerMapJob(source, room: PointerMapRoom(folder: folder.appendingPathComponent("maps")), settings: settings).run().map
        var wish = MemoryPathsWish(target: chain)
        (wish.settings.depth, wish.settings.largestOffset) = (2, 0x40)
        let done = try PointerPathsJob(map, wish, room: PointerMapRoom(folder: folder.appendingPathComponent("paths")), freeSpace: { 1 << 50 }).run { _ in XCTFail("asked") }
        XCTAssertEqual(done.end, .done)
        let program = try XCTUnwrap(map.libraries.first { $0.entry.isProgram }).entry.start
        let page = try XCTUnwrap(try done.held.page(from: 0, count: 1000, bytes: 4, room: 1 << 20) { address, count throws(ReadFault) in
            let bytes = try reader.bytes(address, count)
            return bytes.count == count ? bytes : nil
        })
        let row = try XCTUnwrap(page.rows.first { program + $0.distance == base && $0.offsets == [0x10, 0x18] }, "\(page.rows.count) others")
        XCTAssertTrue(row.now == .at(chain, littleEndian(Int32(777))))
        XCTAssertEqual(rig.allHolds.count, 0, "it was never held")
    }
}
