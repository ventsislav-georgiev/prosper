import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3467: the map of pointers in the memory tool: beside searches, cancelled, its file, its end. The program is made up, but in the last row.
final class ProcessMemoryPointerMapToolTests: XCTestCase {
    private static let heap = MapMakerRig.heap, page = MapMakerRig.page

    /// A made-up program with two pointers in its memory, and one page of fives for a search. A read of either can be held.
    private final class Rig {
        let program = MapMakerRig(words: [(heap + 8, heap + 0x100), (heap + 0x100, heap + 5 * page)])
        let folder: URL, work: LabWork
        let stop = ReadStop(), stamp = Shared<Result<UInt64, ProgramModuleFault>>(.success(1)), isWhole = Shared(true), filters = Shared<[RegionFilter]>([])
        let files = Shared<Result<Bool, ProgramModuleFault>>(.success(true)), mapFault = Shared<ReadFault?>(nil)
        private let holds = Shared(false), scanHolds = Shared(false)
        private let ends = Shared<[LabNews?]>([]), ended = DispatchSemaphore(value: 0)
        let source: PointerMapJob.Source

        init(_ folder: URL, free: UInt64 = 1 << 50) throws {
            self.folder = folder
            let regions = program.regions
            source = PointerMapJob.Source(memory: program.target, map: { [isWhole, filters, mapFault] filter throws(ReadFault) in
                filters.change { $0.append(filter) }
                if let fault = mapFault.value { throw fault }
                return MachMap(regions: regions, isWhole: isWhole.value)
            }, files: { [files] () throws(ProgramModuleFault) in
                guard try files.value.get() else { return nil }
                return ProgramModuleReader.List(stamp: 1, cache: nil, files: [ProgramModuleFound(path: "/Users/example/Secret", header: MapMakerRig.program, isMain: true)])
            }, stamp: { [stamp] () throws(ProgramModuleFault) in try stamp.value.get() })
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: 0x10000, size: 0x4000)
            calls.identity = { _ in one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { [scanHolds, stop] _, address, buffer in
                guard address >= entry.start, address + UInt64(buffer.count) <= entry.start + entry.size else { return (KERN_INVALID_ADDRESS, 0) }
                if scanHolds.change({ defer { $0 = false }; return $0 }) { stop.hold() }
                for index in buffer.indices { buffer[index] = 5 }
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            work = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: folder, workers: 1, freeSpace: { free }), mapSource: source) { [ends, ended] news in
                ends.change { $0.append(news) }
                ended.signal()
            }
        }

        var maps: URL { folder.appendingPathComponent("maps") }
        func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: maps.path)) ?? [] }
        func end() -> LabNews? {
            XCTAssertEqual(ended.wait(timeout: .now() + 60), .success)
            return ends.value.last ?? nil
        }
        func make(_ wish: MemoryMapWish = MemoryMapWish()) throws -> LabNews? {
            XCTAssertEqual(try work.answer(.mapStart(wish)), .started)
            return end()
        }
        /// The next map stands in a read: the first one of all, or the first one of the pointers.
        func holdMap(ofPointers: Bool = false) {
            holds.value = true
            program.target.onRead = { [holds, stop, map = work.map] _ in
                if ofPointers {
                    guard case .mapProgress(let now)? = map.news, now.all > 0 else { return }
                }
                if holds.change({ defer { $0 = false }; return $0 }) { stop.hold() }
            }
        }
        func holdScan() { scanHolds.value = true }
    }

    private static let search = LabCall.scanStart(LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US"), step: 0, .usual)
    /// #3600: after a refusal, which has used the number.
    private static let search2 = LabCall.scanStart(LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US"), step: 0, .usual, set: 2)

    private func rights(_ path: URL) -> mode_t? {
        var info = stat()
        return lstat(path.path, &info) == 0 ? info.st_mode & 0o777 : nil
    }

    // MARK: the map and its file

    func testAMapIsMadeAndOnlyTheOpenOneIsLeft() throws {
        let rig = try Rig(tempDir()), wish = MemoryMapWish(step: 4, readOnlyToo: true, mappedFiles: true, systemLibraries: true)
        try FileManager.default.createDirectory(at: rig.maps, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        guard case .mapMade(let made)? = try rig.make() else { return XCTFail("no map") }
        let map = try XCTUnwrap(rig.work.map.made)
        XCTAssertEqual(made, MemoryMapMade(pointers: 2, size: UInt64(map.size), hasGaps: false, hasLoaded: false))
        XCTAssertTrue(made.fits)
        XCTAssertTrue(map.value(at: Self.heap + 8) == Self.heap + 0x100)
        XCTAssertEqual(rig.names(), [], "nobody finds it")
        XCTAssertEqual(rights(rig.maps), 0o700)
        XCTAssertFalse(rig.work.map.isRunning)
        guard case .mapMade? = try rig.make(wish) else { return XCTFail("no second map") }
        XCTAssertEqual(rig.filters.value, [MemoryMapWish().settings.filter, wish.settings.filter])
        XCTAssertEqual(rig.filters.value.map(\.sharedCache), [false, true])
        XCTAssertTrue(wish.settings.readOnlyToo && wish.settings.mappedFiles && wish.settings.step == 4)
    }

    func testItsFileIsForThePersonAloneAndHasNoNameOnceOpen() throws {
        let program = MapMakerRig(words: [(Self.heap + 8, Self.heap + 0x100)]), room = PointerMapRoom(folder: tempDir().appendingPathComponent("maps")), file = room.newFile()
        let maker = PointerMapMaker(memory: program.target, regions: program.regions, libraries: MapMakerRig.libraries, file: file, settings: program.settings())
        XCTAssertTrue(MapMakerRig.made(maker.run()) != nil)
        XCTAssertEqual(rights(file), 0o600)
        XCTAssertEqual(rights(room.folder), 0o700)
        XCTAssertEqual(try room.open(file).count, 1)
        XCTAssertTrue(rights(file) == nil)
        try Data("no map".utf8).write(to: file)
        XCTAssertThrowsError(try room.open(file))
        XCTAssertTrue(rights(file) == nil, "nor does one that is no map")
    }

    // MARK: one long job at a time

    func testAMapAndASearchNeverRunTogether() throws {
        let rig = try Rig(tempDir())
        rig.holdMap()
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(Self.search), .refused(.mapRuns))
        XCTAssertEqual(try rig.work.answer(.scanNext(LabRule(.changed, .int32, locale: "en_US"))), .refused(.mapRuns))
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .refused(.mapRuns))
        XCTAssertEqual(try rig.work.answer(.readMany([LabPiece(address: 0x10000, count: 2)])), .pieces([[5, 5]]), "calls are answered meanwhile")
        rig.stop.letGo()
        guard case .mapMade? = rig.end() else { return XCTFail("no map") }

        rig.holdScan()
        XCTAssertEqual(try rig.work.answer(Self.search2), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .refused(.alreadyScanning))
        XCTAssertTrue(rig.work.map.made != nil, "a refusal takes nothing away")
        rig.stop.letGo()
        guard case .scanDone? = rig.end() else { return XCTFail("no search") }
    }

    func testAWrongStepIsRefusedByTheToolItself() throws {
        let rig = try Rig(tempDir())
        for step in [0, 1, 5, 7, 16, 255] {
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(LabWire.frame(.call(1, .mapStart(MemoryMapWish(step: step)))))
            guard case .call(1, let call)? = try decoder.next() else { return XCTFail("\(step)") }
            XCTAssertEqual(call, .mapStart(MemoryMapWish(step: step)))
            XCTAssertEqual(try rig.work.answer(call), .refused(.badStep), "\(step)")
        }
        XCTAssertEqual(rig.filters.value.count, 0, "nothing was looked at")
    }

    func testNumbersThatContradictEachOtherAreRefused() {
        let wrong: [LabNews] = [.mapProgress(MemoryMapProgress(done: 2, all: 1, pointers: 0)), .mapMade(MemoryMapMade(pointers: 1, size: PointerMap.size(ofPairs: 1) - 1, hasGaps: false, hasLoaded: false)),
                                .mapMade(MemoryMapMade(pointers: .max, size: 1 << 40, hasGaps: false, hasLoaded: false))]
        for news in wrong {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(LabWire.frame(.news(news)))
            XCTAssertThrowsError(try decoder.next(), "\(news)") { XCTAssertEqual($0 as? StageDecoder.Problem, .payload) }
        }
    }

    // MARK: how it ends

    func testCancelEndsItAtEachStepAndLeavesNothing() throws {
        for ofPointers in [false, true] {
            let rig = try Rig(tempDir())
            rig.work.cancel()   // nothing runs: it does nothing
            rig.holdMap(ofPointers: ofPointers)
            XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), .started)
            XCTAssertTrue(rig.stop.waitUntilHeld())
            rig.work.cancel()
            rig.stop.letGo()
            XCTAssertEqual(rig.end(), .mapStopped(.cancelled, limit: 0), "\(ofPointers)")
            XCTAssertTrue(rig.work.map.made == nil)
            XCTAssertEqual(rig.names(), [])
            guard case .mapMade? = try rig.make() else { return XCTFail("the next one is made") }
        }
    }

    func testWithTheProgramTheMapGoes() throws {
        let rig = try Rig(tempDir())
        guard case .mapMade? = try rig.make() else { return XCTFail("no map") }
        weak var held = rig.work.map.made
        XCTAssertTrue(held != nil)
        rig.work.clear()
        XCTAssertTrue(held == nil, "its room on the disk is free")
        XCTAssertEqual(rig.names(), [])

        // Closed in the middle: whoever waits for the end finds no file.
        let other = try Rig(tempDir()), isOver = expectation(description: "over")
        other.holdMap(ofPointers: true)
        XCTAssertEqual(try other.work.answer(.mapStart(MemoryMapWish())), .started)
        XCTAssertTrue(other.stop.waitUntilHeld())
        other.work.clear()
        other.work.map.whenOver(within: 60, on: .global()) { isOver.fulfill() }
        other.stop.letGo()
        wait(for: [isOver], timeout: 120)
        XCTAssertTrue(other.work.map.made == nil && !other.work.map.isRunning)
        XCTAssertEqual(other.names(), [])
    }

    func testAFileThatACrashLeftGoesAtTheNextStart() throws {
        let folder = tempDir(), room = LabMap.room(ScanSettings(folder: folder)), left = room.newFile(), other = room.folder.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: room.folder, withIntermediateDirectories: true)
        for file in [left, other] { try Data("x".utf8).write(to: file) }
        var system = LabToolRig.system()
        // A younger one may be another tool's.
        system.date = { Date(timeIntervalSinceNow: 120) }
        let rig = try LabToolRig(system, asker: nil, folder: folder)
        XCTAssertEqual(try rig.next(), .ask)
        XCTAssertTrue(rig.waitFor { (try? FileManager.default.contentsOfDirectory(atPath: room.folder.path)) == ["other"] })
    }

    func testAFileLoadedMeanwhileIsTold() throws {
        let rig = try Rig(tempDir())
        let rows: [(Result<UInt64, ProgramModuleFault>, Bool)] = [(.success(1), false), (.success(2), true), (.failure(.unreadable), true)]
        for (stamp, want) in rows {
            rig.stamp.value = stamp
            guard case .mapMade(let made)? = try rig.make() else { return XCTFail("no map") }
            XCTAssertEqual(made.hasLoaded, want, "\(stamp)")
        }
        rig.stamp.value = .failure(.targetGone)
        XCTAssertEqual(try rig.make(), nil, "the program ended")
        XCTAssertTrue(rig.work.map.made == nil)
        XCTAssertEqual(rig.names(), [])
    }

    func testEachReasonIsTold() throws {
        let rig = try Rig(tempDir())
        rig.isWhole.value = false
        guard case .mapMade(let made)? = try rig.make() else { return XCTFail("no map") }
        XCTAssertTrue(made.hasGaps, "the walk through the memory ended early")
        let lists: [(Result<Bool, ProgramModuleFault>, LabNews?)] = [
            (.success(false), .mapStopped(.changing, limit: 0)), (.failure(.noList), .mapStopped(.noModuleList, limit: 0)), (.failure(.tooMany), .mapStopped(.tooManyModules, limit: 0)),
            (.failure(.unreadable), .mapStopped(.unreadable, limit: 0)), (.failure(.targetGone), nil),
        ]
        for (list, want) in lists {
            rig.files.value = list
            XCTAssertEqual(try rig.make(), want, "\(list)")
            XCTAssertTrue(rig.work.map.made == nil, "the map before it is gone")
        }
        rig.mapFault.value = .unreadable
        XCTAssertEqual(try rig.make(), .mapStopped(.unreadable, limit: 0))
        rig.mapFault.value = .targetGone
        XCTAssertEqual(try rig.make(), nil)
        XCTAssertEqual(try Rig(tempDir(), free: 0).make(), .mapStopped(.freeSpace, limit: ScanLimits().mustStayFree))
        XCTAssertEqual(LabMap.news(.size(limit: 7)), .mapStopped(.size, limit: 7))
        XCTAssertEqual(LabMap.news(.file(.diskFull)), .mapStopped(.file, limit: 0))
    }

    // MARK: over the pipe

    /// The tool with the made-up program behind it. The port is the practice program's.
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

    /// A late word only makes the time longer, so a slow Mac turns nothing red.
    func testProgressComesTenTimesASecondAtMostAndCancelEndsIt() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let made = try Rig(tempDir()), rig = try server(made, practice)
        let isHeld = Shared(true)
        made.program.target.onRead = { [stop = made.stop] _ in if isHeld.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
        let from = DispatchTime.now().uptimeNanoseconds
        rig.say(.call(1, .mapStart(MemoryMapWish())))
        XCTAssertEqual(try rig.next(), .reply(1, .started))
        for number in 1...5 {
            guard case .news(.mapProgress)? = try rig.next() else { return XCTFail("\(number)") }
        }
        XCTAssertGreaterThanOrEqual(Double(DispatchTime.now().uptimeNanoseconds - from) / 1e9, 0.49)
        rig.say(.cancel())
        rig.say(.call(2, .modulesStamp))
        // Its answer comes behind the cancel, so that is heard before the read goes on.
        var last = try rig.next()
        while case .news(.mapProgress)? = last { last = try rig.next() }
        guard case .reply(2, _)? = last else { return XCTFail("\(String(describing: last))") }
        made.stop.letGo()
        last = try rig.next()
        while case .news(.mapProgress)? = last { last = try rig.next() }
        XCTAssertEqual(last, .news(.mapStopped(.cancelled, limit: 0)))
    }

    func testTheToolEndsBehindAMapThatIsBeingMade() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let made = try Rig(tempDir()), rig = try server(made, practice), isHeld = Shared(true)
        made.program.target.onRead = { [stop = made.stop] _ in if isHeld.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
        rig.say(.call(1, .mapStart(MemoryMapWish())))
        XCTAssertEqual(try rig.next(), .reply(1, .started))
        XCTAssertTrue(made.stop.waitUntilHeld())
        rig.say(.stop)
        var last = try rig.next()
        while case .news(.mapProgress)? = last { last = try rig.next() }
        XCTAssertEqual(last, .stopped)
        XCTAssertTrue(rig.exit.value == nil, "a map is still being made")
        made.stop.letGo()
        XCTAssertEqual(rig.ended(), .done)
        XCTAssertEqual(made.names(), [])
    }

    // MARK: a real program

    func testTheMapOfAStartedProgram() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        let reader = try rig.reader(), base = try XCTUnwrap(try rig.addresses()["base"])
        let middle = try reader.bytes(base, 8).withUnsafeBytes { try XCTUnwrap($0.count == 8 ? $0.loadUnaligned(as: UInt64.self) : nil) }
        var source = PointerMapJob.Source(reader), wish = MemoryMapWish().settings
        let all = source.map
        // Without the large empty rooms the system sets aside for small pieces: this build is slow.
        source.map = { filter throws(ReadFault) in
            let map = try all(filter)
            return MachMap(regions: map.regions.filter { one in one.memory.size < 32 << 20 || [base, middle].contains { $0 >= one.memory.start && $0 - one.memory.start < one.memory.size } }, isWhole: map.isWhole)
        }
        wish.freeSpace = { 1 << 50 }
        let made = try PointerMapJob(source, room: PointerMapRoom(folder: tempDir().appendingPathComponent("maps")), settings: wish).run()
        XCTAssertTrue(made.map.value(at: base) == middle)
        XCTAssertTrue(made.map.libraries.first?.entry.isProgram == true)
        XCTAssertFalse(made.hasLoaded)
        XCTAssertEqual(rig.allHolds.count, 0, "it was never held")
    }
}
