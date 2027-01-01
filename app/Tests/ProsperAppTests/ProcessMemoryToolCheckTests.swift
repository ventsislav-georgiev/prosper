import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3616: a list of paths of an earlier start in the memory tool: what is taken, what a check makes of it, and that the old list is there after
/// whatever ends one early. The program is made up.
final class ProcessMemoryToolCheckTests: XCTestCase {
    private typealias Tool = ProcessMemoryPointerPathsToolTests

    private static let page = MapMakerRig.page, own = "/Users/example/libOwn.dylib", gone = "/Users/example/libGone.dylib"
    /// Where that library lies now.
    private static let library = Tool.heap + 30 * page
    private static let uuid = UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))

    /// The list of an earlier start, in which all lay elsewhere. Of the program of that rig it has the five ways that hold, one of `own` that holds
    /// too, one that was right by chance, and one of a library that is not there any more.
    private struct Old {
        var path = "/Users/example/Secret", uuid: UUID?, target: UInt64 = 0x6100_0001_2000
        /// Nil: all of them. Else by their place.
        var only: [Int]?
        /// Ways that miss, each 8 bytes further on. They make the file longer, so it can be told from all others.
        var more = 0
        /// Where those begin in the data.
        var from: UInt64 = 0x400
        /// How long the data is.
        var pages: UInt64 = 2

        func write(_ folder: URL) throws -> URL {
            let page = ProcessMemoryToolCheckTests.page, start: UInt64 = 0x1_4000_0000
            func library(_ name: String, _ path: String, _ start: UInt64, _ uuid: UUID? = nil, isProgram: Bool = false) -> PointerMapLibrary {
                var segments = [PointerMapSegment(name: "__TEXT", start: start, length: page, access: [.read, .run])]
                if isProgram { segments.append(PointerMapSegment(name: "__DATA", start: start + page, length: pages * page, access: [.read, .write])) }
                return PointerMapLibrary(entry: .init(name: name, path: path, start: start, size: page, isProgram: isProgram), uuid: uuid, isApple: false, segments: segments)
            }
            let writer = try PointerMapRig.writer(folder.appendingPathComponent("\(UUID().uuidString).map"), mask: PointerMapSettings.addressBits)
            try writer.add([PointerPair(place: start + page, value: start + page)])
            let map = folder.appendingPathComponent("\(UUID().uuidString).map"), second = try PointerMapRig.writer(map, mask: PointerMapSettings.addressBits)
            try second.add([PointerPair(place: start + page, value: start + page)])
            try second.finish(libraries: [library("Secret", path, start, uuid, isProgram: true), library("libOwn.dylib", ProcessMemoryToolCheckTests.own, start + 0x1000_0000),
                                          library("libGone.dylib", ProcessMemoryToolCheckTests.gone, start + 0x2000_0000)],
                              regions: [.init(start: start + page, length: pages * page, tag: .other, access: [.read, .write])], names: [])
            func way(_ library: Int, _ offset: UInt64, _ offsets: [Int64]) -> PointerPath { PointerPath(start: PointerMapSpot(library: library, segment: library == 0 ? 1 : 0, offset: offset), offsets: offsets) }
            var all = Tool.known.map { way(0, $0.distance - page, $0.offsets) } + [way(1, 0x200, [0x20]), way(0, 0x48, [0x10]), way(2, 0x100, [8])]
            if let only { all = only.map { all[$0] } }
            all += (0..<more).map { way(0, from + UInt64($0) * 8, [8]) }
            let file = folder.appendingPathComponent("\(UUID().uuidString).paths")
            let paths = try PointerResultsWriter(file: file, map: try PointerMap(opening: map), target: target, settings: PointerSearchSettings(), starts: 3, limits: .init(free: 0))
            _ = try paths.add(all)
            try paths.finish(.done)
            return file
        }

        func handed(_ folder: URL) throws -> LabHanded { try LabHanded.taking(try write(folder)) }
    }

    /// The start that runs now, with both libraries where they lie in it. `uuid`: the program's own file says it.
    private func rig(limits: PointerResultsWriter.Limits = .init(), more: [(UInt64, UInt64)] = [], uuid: Bool = false, twice: Bool = false) throws -> Tool.Rig {
        func name(_ text: String) -> UInt64 { text.utf8.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        let at = Self.library, words: [UInt64] = [0x0100_000C_FEED_FACF, 2 | 6 << 32, 1 | 72 << 32, 0, 0x19 | 72 << 32, name("__TEXT"), 0, at, Self.page, 0, Self.page, 5 | 5 << 32, 0]
        var all = words.enumerated().map { (at + UInt64($0.offset) * 8, $0.element) } + [(at + 0x200, Tool.target - 0x20), (Tool.data + 0x48, Tool.heap + 0x2000)] + more
        if uuid { all += [(MapMakerRig.program + 16, 3 | 168 << 32), (MapMakerRig.program + 176, 0x1B | 24 << 32), (MapMakerRig.program + 184, 0x0807_0605_0403_0201), (MapMakerRig.program + 192, 0x100F_0E0D_0C0B_0A09)] }
        let loaded = ProgramModuleFound(path: Self.own, header: at, isMain: false)
        let rig = try Tool.Rig(tempDir(), limits: limits, more: all, also: twice ? [loaded, ProgramModuleFound(path: Self.own, header: Tool.heap + 20 * Self.page, isMain: false)] : [loaded])
        rig.live.change { live in for (place, value) in all { live[place] = value } }
        return rig
    }

    /// How many numbers of this process lead to a file without a name that is so long.
    private func open(_ size: UInt64) -> Int {
        (0..<getdtablesize()).count { number in
            var info = stat()
            return fstat(number, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 0 && UInt64(exactly: info.st_size) == size
        }
    }

    private func bytes(_ rig: Tool.Rig) throws -> [UInt8] {
        let handed = try XCTUnwrap(rig.work.paths.found).results.handed()
        return handed.use { number in
            var all = [UInt8](repeating: 0, count: Int(handed.size))
            return pread(number, &all, all.count, 0) == all.count ? all : []
        }
    }

    private func take(_ old: Old, _ rig: Tool.Rig) throws -> LabReply { try rig.work.answer(.takePaths(try old.handed(tempDir()))) }
    private func check(_ rig: Tool.Rig, _ address: UInt64 = ProcessMemoryPointerPathsToolTests.target) throws -> LabReply { try rig.work.answer(.checkPaths(address)) }
    private static func checked(_ before: UInt64, _ kept: UInt64, missing: UInt32 = 1, changed: UInt32 = 0) -> LabNews { .pathsChecked(MemoryPathsChecked(before: before, kept: kept, missing: missing, changed: changed)) }

    // MARK: what it is for

    func testATrueWayIsKeptAndOneByChanceGoes() throws {
        let rig = try rig(), old = Old(), size: UInt64, first: [UInt8]
        XCTAssertEqual(try check(rig), .refused(.noPaths))
        do {
            let file = try old.write(tempDir())
            first = Array(try Data(contentsOf: file))
            let handed = try LabHanded.taking(file)
            size = handed.size
            XCTAssertEqual(try rig.work.answer(.takePaths(handed)), .pathsTaken(count: 8, depth: UInt8(PointerSearchSettings().depth)))
            XCTAssertEqual(open(size), 2, "this row's own and the tool's clone")
        }
        XCTAssertEqual(open(size), 1)
        XCTAssertEqual(try bytes(rig), first)
        // Each followed in the program as it runs now: that of the missing library has no start, and gets no address.
        let page = try XCTUnwrap(try rig.page())
        XCTAssertEqual(page.rows.map(\.offsets), [[8], [0x10], [0x40], [0x10, 0], [0x18, 0x20, 0x10], [8, 8, 8, 0x18], [8], [0x20]])
        XCTAssertEqual(page.rows.map { if case .at(let address, _) = $0.now { address } else { nil } }, [Tool.target, Tool.heap + 0x2010, Tool.target, Tool.target, Tool.target, Tool.target, nil, Tool.target])
        XCTAssertTrue(page.rows.dropLast().last?.now == .broken(step: 0))

        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(8, 6))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), [[8], [0x40], [0x10, 0], [0x18, 0x20, 0x10], [8, 8, 8, 0x18], [0x20]])
        XCTAssertEqual(open(size), 0, "the old one is let go before the end is said")
        let new = try XCTUnwrap(rig.work.paths.found).results
        XCTAssertEqual(new.starts, 3, "nothing counts starts here")
        XCTAssertTrue(new.checked?.address == Tool.target)
        guard case .handed(let handed) = try rig.work.answer(.handPaths) else { return XCTFail("no list") }
        XCTAssertEqual(handed.size, UInt64(new.size))
        XCTAssertLessThan(handed.size, size)
        XCTAssertEqual(rig.names(), [], "nothing has a name")

        // That one goes back too, and a second check changes nothing. Another place than the value's: none is left.
        XCTAssertEqual(try rig.work.answer(.takePaths(handed)), .pathsTaken(count: 6, depth: UInt8(PointerSearchSettings().depth)))
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(6, 6, missing: 0))
        XCTAssertEqual(try check(rig, Tool.heap + 0x6000), .started)
        XCTAssertEqual(rig.next(), Self.checked(6, 0, missing: 0))
        XCTAssertEqual(try rig.page()?.count, 0)
        XCTAssertEqual(try check(rig), .started, "a list without paths is one")
        XCTAssertEqual(rig.next(), Self.checked(0, 0, missing: 0))
    }

    func testAnotherVersionIsTakenAndALibraryThatIsThereTwiceIsMissing() throws {
        let rig = try rig(twice: true)
        XCTAssertEqual(try take(Old(uuid: UUID(), more: 1), rig), .pathsTaken(count: 9, depth: UInt8(PointerSearchSettings().depth), isOtherBuild: true))
        XCTAssertEqual(try rig.page()?.rows.filter { $0.now == .broken(step: 0) }.count, 2, "both libraries")
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(9, 5, missing: 2, changed: 1))
    }

    /// Ways that all miss by the same distance: this check only says that they miss, and does not look for that distance.
    func testItDoesNotLookForMovedStarts() throws {
        let rig = try rig(more: (0..<30).map { (Tool.data + 0x800 + $0 * 8, Tool.target - 8) }), old = Old(only: [], more: 40)
        XCTAssertEqual(try take(old, rig), .pathsTaken(count: 40, depth: UInt8(PointerSearchSettings().depth)))
        let list = try XCTUnwrap(rig.work.paths.found).results, ground = try XCTUnwrap(try rig.source.ground(for: list) { false })
        for finds in [true, false] {
            var wish = PointerCheckWish(.address(Tool.target))
            wish.findsMoves = finds
            let end = PointerCheckRig.check(list, ground.place, wish, to: tempDir().appendingPathComponent("paths/new.paths")).run()
            XCTAssertEqual(PointerCheckRig.done(end)?.proposed.map(\.distance), finds ? [0x3B0] : [], "\(finds): the nearest of those at which 30 of the 40 are right")
        }
        let before = rig.program.target.reads
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(40, 0, missing: 0))
        XCTAssertLessThan(rig.program.target.reads - before, 16, "the head of the program and one page of it")
    }

    // MARK: what ends one early

    private enum Moment: CaseIterable { case begins, looks, follows, isWhole }

    /// Holds the work at that moment, until `stop` lets go.
    private func hold(_ rig: Tool.Rig, at moment: Moment) -> ReadStop {
        let stop = ReadStop(), armed = Shared(false), once: @Sendable () -> Bool = { armed.change { defer { $0 = false }; return $0 } }
        let paths = rig.work.paths, follows = moment == .follows
        switch moment {
        case .begins: paths.onChecking = { stop.hold() }
        case .isWhole: paths.onChecked = { stop.hold() }
        case .looks, .follows:
            paths.onChecking = { armed.value = true }
            rig.program.target.onRead = { [weak paths] _ in if !follows || paths?.news != nil, once() { stop.hold() } }
        }
        return stop
    }

    func testACancelAtAnyMomentKeepsTheOldList() throws {
        for (place, moment) in Moment.allCases.enumerated() {
            let rig = try rig(), target = rig.program.target
            XCTAssertEqual(try take(Old(more: 10 + place), rig), .pathsTaken(count: UInt64(18 + place), depth: UInt8(PointerSearchSettings().depth)))
            let list = try XCTUnwrap(rig.work.paths.found), before = try bytes(rig), stop = hold(rig, at: moment)
            XCTAssertEqual(try check(rig), .started)
            XCTAssertTrue(stop.waitUntilHeld(), "\(moment)")
            switch moment {
            case .begins, .looks: XCTAssertTrue(rig.work.telling == nil)
            case .follows: XCTAssertEqual(rig.work.telling, .checkProgress(MemoryPathsCheckProgress(done: 0, all: UInt64(18 + place), kept: 0)))
            case .isWhole: XCTAssertEqual(rig.work.telling, .checkProgress(MemoryPathsCheckProgress(done: UInt64(18 + place), all: UInt64(18 + place), kept: 6)))
            }
            let reads = target.reads
            rig.work.cancel()
            stop.letGo()
            XCTAssertEqual(rig.next(), .checkStopped(.cancelled, limit: 0), "\(moment)")
            // A file's head that is being read is read to its end (ImageWork asks every 16384 steps). No path is followed.
            XCTAssertLessThanOrEqual(target.reads - reads, moment == .looks ? 3 : 0, "\(moment): the program is not read any more")
            XCTAssertTrue(rig.work.paths.found === list, "\(moment)")
            XCTAssertEqual(try bytes(rig), before, "\(moment)")
            XCTAssertEqual(rig.names(), [])
            (rig.work.paths.onChecking, rig.work.paths.onChecked, target.onRead) = ({}, {}, { _ in })
            XCTAssertEqual(try check(rig), .started, "the next one begins")
            XCTAssertEqual(rig.next(), Self.checked(UInt64(18 + place), 6))
        }
    }

    func testTheEndOfTheProgramMidwayKeepsTheOldList() throws {
        for moment in [Moment.looks, .follows] {
            let rig = try rig(), stop = hold(rig, at: moment), other = try Old(more: 20).handed(tempDir())
            XCTAssertEqual(try take(Old(), rig), .pathsTaken(count: 8, depth: UInt8(PointerSearchSettings().depth)))
            let list = try XCTUnwrap(rig.work.paths.found)
            XCTAssertEqual(try check(rig), .started)
            XCTAssertTrue(stop.waitUntilHeld())
            rig.program.target.end()
            stop.letGo()
            XCTAssertEqual(rig.next(), .checkStopped(.programEnded, limit: 0), "\(moment)")
            XCTAssertTrue(rig.work.paths.found === list)
            guard case .handed(let handed) = try rig.work.answer(.handPaths) else { return XCTFail("it can still be handed on") }
            XCTAssertEqual(handed.size, UInt64(list.results.size))
            for call in [LabCall.checkPaths(Tool.target), .takePaths(other)] { XCTAssertThrowsError(try rig.work.answer(call)) { XCTAssertTrue($0 as? ReadFault == .targetGone) } }
            XCTAssertTrue(rig.work.paths.found === list)
            XCTAssertEqual(rig.names(), [])
        }
    }

    func testWithoutRoomThereIsNoNewListAndNoQuestion() throws {
        // The limit of a file is not one: no check makes a list longer.
        let rig = try rig(limits: .init(file: 1, free: 5000))
        rig.free.value = ScanLimits().mustStayFree - 1
        XCTAssertEqual(try take(Old(), rig), .refused(.noFreeSpace))
        rig.free.value += 1
        XCTAssertEqual(try take(Old(), rig), .pathsTaken(count: 8, depth: UInt8(PointerSearchSettings().depth)))
        let list = try XCTUnwrap(rig.work.paths.found)
        rig.free.value = 5001
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), .checkStopped(.freeSpace, limit: 5000))
        XCTAssertTrue(rig.work.paths.found === list)
        XCTAssertEqual(rig.names(), [])
        XCTAssertFalse(rig.work.paths.isRunning)
        rig.free.value = 1 << 40
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(8, 6))
        XCTAssertEqual(Set(MemoryPathsCheckStop.allCases.map { $0.words(limit: 5) }).count, MemoryPathsCheckStop.allCases.count)
    }

    func testAClosedProgramHoldsNoListAndTakesNone() throws {
        let rig = try rig(), old = Old(more: 30), stop = hold(rig, at: .isWhole), handed = try old.handed(tempDir())
        XCTAssertEqual(try rig.work.answer(.takePaths(handed)), .pathsTaken(count: 38, depth: UInt8(PointerSearchSettings().depth)))
        XCTAssertEqual(try check(rig), .started)
        XCTAssertTrue(stop.waitUntilHeld())
        rig.work.clear()
        stop.letGo()
        XCTAssertEqual(rig.next(), .checkStopped(.cancelled, limit: 0))
        XCTAssertTrue(rig.work.paths.found == nil)
        XCTAssertEqual(open(handed.size), 1, "this row's own")
        XCTAssertEqual(try rig.work.answer(.takePaths(handed)), .refused(.cannotTake))
        XCTAssertEqual(open(handed.size), 1)
        XCTAssertEqual(rig.names(), [])
    }

    // MARK: beside others

    func testItIsOneOfTheLongJobs() throws {
        let rig = try rig(), other = try Old(more: 40).handed(tempDir()), rule = LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US")
        try rig.makeMap()
        XCTAssertEqual(try rig.work.answer(.pathsStart(Tool.wish(2))), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 2))
        for call in [LabCall.checkPaths(Tool.target), .takePaths(other)] { XCTAssertEqual(try rig.work.answer(call), .refused(.pathsRun)) }
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        XCTAssertEqual(rig.next(), Tool.found(2, .paths))
        rig.holdScan()
        XCTAssertEqual(try rig.work.answer(.scanStart(rule, step: 0, .usual)), .started)
        XCTAssertTrue(rig.stop.waitUntilHeld())
        XCTAssertEqual(try check(rig), .refused(.alreadyScanning))
        rig.stop.letGo()
        guard case .scanDone? = rig.next() else { return XCTFail("no search") }

        let list = try XCTUnwrap(rig.work.paths.found), stop = hold(rig, at: .follows)
        XCTAssertEqual(try check(rig), .started)
        XCTAssertTrue(stop.waitUntilHeld())
        let calls: [LabCall] = [.checkPaths(Tool.target), .takePaths(other), .handPaths, .pathsStart(Tool.wish()), .takeStart(1, address: 1, other), .mapStart(MemoryMapWish()), .textsStart(MemoryTextsWish(number: 1)), .scanNext(rule),
                                .scanStart(rule, step: 0, .usual, set: 2)]
        for call in calls { XCTAssertEqual(try rig.work.answer(call), .refused(.checkRuns), "\(call)") }
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: true)), .refused(.noLimit))
        XCTAssertEqual(try rig.page()?.count, 2, "the old list answers meanwhile")
        XCTAssertTrue(rig.work.paths.found === list)
        stop.letGo()
        XCTAssertEqual(rig.next(), Self.checked(2, 2, missing: 0))
        XCTAssertEqual(try rig.work.answer(.pathsStart(Tool.wish())), .started)
        XCTAssertEqual(rig.next(), Tool.found(5, .done), "the library of this row lies in a mapped file, which no map takes unless it is asked to")
    }

    // MARK: what is refused

    func testWhatIsNoListOfThisProgramIsRefusedAndTheOldOneStands() throws {
        let rig = try rig(), folder = tempDir(), bad = Old(more: 51), all = Array(try Data(contentsOf: try bad.write(folder))), long = UInt64(all.count)
        XCTAssertEqual(try take(Old(more: 50), rig), .pathsTaken(count: 58, depth: UInt8(PointerSearchSettings().depth)))
        let list = try XCTUnwrap(rig.work.paths.found), before = try bytes(rig)
        var other = bad, damaged = all
        other.path = "/Users/example/Other"
        damaged[PointerMapHead.size + 8] ^= 1
        let sizes = [long, try other.handed(folder).size, long - 8, 4000, UInt64(list.results.size)]
        let rows: [(String, LabHanded, LabNo)] = [
            ("another program", try other.handed(folder), .otherProgram),
            ("open for writing", try .madeUp(folder, all, mode: O_RDWR), .cannotTake),
            ("has a name", try .madeUp(folder, all, keepsName: true), .cannotTake),
            ("another length than told", LabHanded(size: long + 8, file: try bad.handed(folder).file), .cannotTake),
            ("cut", try .madeUp(folder, Array(all.dropLast(8))), .cannotTake),
            ("a row that is not as it was written", try .madeUp(folder, damaged), .cannotTake),
            ("somebody else's words", try .madeUp(folder, [UInt8](repeating: 7, count: 4000)), .cannotTake),
        ]
        let held = sizes.map(open)
        for (name, handed, want) in rows {
            XCTAssertEqual(try rig.work.answer(.takePaths(handed)), .refused(want), name)
            XCTAssertEqual(sizes.map(open), held, "\(name): only this row's own")
            XCTAssertTrue(rig.work.paths.found === list, name)
        }
        XCTAssertEqual(try bytes(rig), before)
        XCTAssertEqual(rig.names(), [])
    }

    /// No way starts in the program's own file, so the list does not say its path: then only the same build is the same program.
    func testAListOfLibrariesAloneIsTakenForTheSameBuildOnly() throws {
        let known = try rig(uuid: true), unknown = try rig()
        XCTAssertEqual(try take(Old(uuid: Self.uuid, only: [5]), known), .pathsTaken(count: 1, depth: UInt8(PointerSearchSettings().depth)))
        XCTAssertEqual(try check(known), .started)
        XCTAssertEqual(known.next(), Self.checked(1, 1, missing: 0))
        for (rig, uuid) in [(known, UUID()), (known, nil), (unknown, Self.uuid), (unknown, nil)] as [(Tool.Rig, UUID?)] {
            XCTAssertEqual(try take(Old(uuid: uuid, only: [5]), rig), .refused(.otherProgram))
        }
    }

    func testAnAddressWhereNothingIsIsRefusedAndTheListStands() throws {
        // A pointer that is 0 and a step of 0 end at 0.
        let rig = try rig()
        XCTAssertEqual(try take(Old(), rig), .pathsTaken(count: 8, depth: UInt8(PointerSearchSettings().depth)))
        let list = try XCTUnwrap(rig.work.paths.found)
        for address in [0, .max, 0x2_0000_0000, Tool.heap + 9 * Self.page] as [UInt64] { XCTAssertEqual(try check(rig, address), .refused(.notInMemory), "\(address)") }
        rig.program.target.spoil(page: Tool.target)
        XCTAssertEqual(try check(rig), .refused(.notInMemory), "cannot be read")
        XCTAssertTrue(rig.work.paths.found === list)
        XCTAssertFalse(rig.work.paths.isRunning)
    }

    // MARK: the way there

    func testTheWordsAndTheFileOfTheCalls() throws {
        let handed = try LabHanded.madeUp(tempDir(), [UInt8](repeating: 7, count: 211)), taking = LabWire.frame(.call(7, .takePaths(handed)))
        XCTAssertEqual(taking, [0, 0, 0, 15, 21, 5, 0, 0, 0, 7, 28, 0, 0, 0, 0, 0, 0, 0, 211])
        XCTAssertEqual(LabWire.frame(.call(7, .checkPaths(0x0102030405060708))), [0, 0, 0, 15, 21, 5, 0, 0, 0, 7, 29, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(LabWire.frame(.reply(1, .pathsTaken(count: 258, depth: 5))), [0, 0, 0, 17, 21, 6, 0, 0, 0, 1, 21, 0, 0, 0, 0, 0, 0, 1, 2, 5, 0])
        let eight = { (number: UInt8) -> [UInt8] in [0, 0, 0, 0, 0, 0, 0, number] }
        XCTAssertEqual(LabWire.frame(.news(.checkProgress(MemoryPathsCheckProgress(done: 2, all: 3, kept: 1)))), [0, 0, 0, 27, 21, 7, 18] + eight(2) + eight(3) + eight(1))
        XCTAssertEqual(LabWire.frame(.news(Self.checked(3, 2, missing: 1, changed: 4))), [0, 0, 0, 27, 21, 7, 19] + eight(3) + eight(2) + [0, 0, 0, 1, 0, 0, 0, 4])
        XCTAssertEqual(LabWire.frame(.news(.checkStopped(.freeSpace, limit: 9))), [0, 0, 0, 12, 21, 7, 20, 2] + eight(9))
        XCTAssertEqual([LabNo.checkRuns, .notInMemory].map(\.rawValue), [39, 40])
        for call in [LabCall.takePaths(handed), .checkPaths(1)] {
            XCTAssertFalse(call.isOnlyReading, "\(call)")
            XCTAssertTrue(call.fits && call.makesSense)
        }
        XCTAssertEqual("\(LabCall.takePaths(handed))", "LabCall(takePaths, a file of 211 bytes)")
        XCTAssertEqual("\(LabCall.checkPaths(0xABCDEF))", "LabCall(checkPaths)", "no address")

        // The file goes with its call, and no other number of it stays.
        let ends = try XCTUnwrap(StagePipe.pair()), out = LabOutbox()
        defer { close(ends.prosper); close(ends.helper) }
        XCTAssertTrue(out.send(.call(7, .takePaths(handed)), to: ends.prosper) && out.send(.call(8, .checkPaths(1)), to: ends.prosper))
        do {
            var decoder = LabDecoder(longest: LabWire.longestCall), got: [LabMessage] = []
            while case .load(let load) = StagePipe.receiveLoad(ends.helper) {
                decoder.push(load)
                while let message = try decoder.next() { got.append(message) }
            }
            guard case .call(7, .takePaths(let came))? = got.first else { return XCTFail("\(got)") }
            XCTAssertTrue(came.isRight)
            XCTAssertEqual(got.last, .call(8, .checkPaths(1)))
            XCTAssertEqual(open(211), 2)
        }
        XCTAssertEqual(open(211), 1)

        func problem(_ frame: [UInt8], _ file: StageFile? = nil) -> StageDecoder.Problem? {
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(StageLoad(bytes: frame, cargo: file.map(StageCargo.one) ?? .none))
            do throws(StageDecoder.Problem) { _ = try decoder.next(); return nil } catch { return error }
        }
        XCTAssertNil(problem(taking, handed.file))
        XCTAssertEqual(problem(taking), .payload, "without its file")
        XCTAssertEqual(problem(LabWire.frame(.call(1, .checkPaths(1))), handed.file), .payload, "a file it has none of")
        // Numbers that no tool of ours says.
        let most = UInt64(MemoryPathsWish.mostPaths)
        let wrong: [LabMessage] = [.reply(1, .pathsTaken(count: most + 1, depth: 5)), .reply(1, .pathsTaken(count: 1, depth: 0)), .reply(1, .pathsTaken(count: 1, depth: 11)),
                                   .news(.checkProgress(MemoryPathsCheckProgress(done: 1, all: 2, kept: 2))), .news(.checkProgress(MemoryPathsCheckProgress(done: 3, all: 2, kept: 1))),
                                   .news(.checkProgress(MemoryPathsCheckProgress(done: 1, all: most + 1, kept: 1))), .news(Self.checked(1, 2)), .news(Self.checked(most + 1, 2))]
        for message in wrong { XCTAssertEqual(problem(LabWire.frame(message)), .payload, "\(message)") }
    }

    func testProsperHandsOverOnlyAFileAsItShouldBeAndHearsTheAnswers() throws {
        typealias Got = Result<MemoryAnswer, MemoryNo>
        let folder = tempDir(), handed = try LabHanded.madeUp(folder, [UInt8](repeating: 7, count: 213)), tool = ProcessMemoryToolClientTests.MadeUp()
        func said(_ handed: LabHanded) -> Shared<Got?> {
            let got = Shared<Got?>(nil)
            tool.client.takePaths(handed) { got.value = $0 }
            return got
        }
        func asked() -> Shared<Got?> {
            let got = Shared<Got?>(nil)
            tool.client.ask(.checkPaths(5)) { got.value = $0 }
            return got
        }
        func wait(_ got: Shared<Got?>) -> Got? {
            let end = Date(timeIntervalSinceNow: 60)
            while got.value == nil, Date() < end { usleep(1000) }
            return got.value
        }
        XCTAssertEqual(wait(said(handed)), .failure(.notOpen))
        XCTAssertEqual(wait(asked()), .failure(.notOpen))
        try tool.open()
        for wrong in [try LabHanded.madeUp(folder, mode: O_RDWR), try .madeUp(folder, keepsName: true), LabHanded(size: 9, file: handed.file)] { XCTAssertEqual(wait(said(wrong)), .failure(.cannotTake)) }
        for (reply, want) in [(LabReply.pathsTaken(count: 8, depth: 5), Got.success(.pathsTaken(count: 8, depth: 5))), (.refused(.otherProgram), .failure(.otherProgram)), (.refused(.checkRuns), .failure(.checkRuns))] {
            let got = said(handed)
            // The first word since it is open: nothing of the wrong ones went out.
            guard case .call(let number, .takePaths(let came))? = try tool.next() else { return XCTFail("no call") }
            XCTAssertTrue(came.isRight)
            tool.say([.reply(number, reply)])
            XCTAssertEqual(wait(got), want)
        }
        for (reply, want) in [(LabReply.started, Got.success(.started)), (.refused(.notInMemory), .failure(.notInMemory))] {
            let got = asked()
            guard case .call(let number, .checkPaths(5))? = try tool.next() else { return XCTFail("no call") }
            tool.say([.reply(number, reply)])
            XCTAssertEqual(wait(got), want)
        }
        let got = asked()
        guard case .call(let number, .checkPaths)? = try tool.next() else { return XCTFail("no call") }
        tool.say([.reply(number, .pathsTaken(count: 1, depth: 1))])
        XCTAssertEqual(tool.events.end, .ended(.broken), "no answer to this")
        XCTAssertEqual(wait(got), .failure(.over))
        tool.close()
        XCTAssertTrue(handed.isRight, "Prosper's own stays for the next tool")

        let now = MemoryPathsCheckProgress(done: 2, all: 3, kept: 1), checked = MemoryPathsChecked(before: 3, kept: 2, missing: 1, changed: 1)
        XCTAssertEqual([LabNews.checkProgress(now), .pathsChecked(checked), .checkStopped(.freeSpace, limit: 5)].map { MemoryNews(.news($0)) }, [.checkProgress(now), .pathsChecked(checked), .checkStopped(.freeSpace, limit: 5)])
    }

    // MARK: #3617: a cancel of a taking, and forgetting

    func testACancelEndsATakingAndTheOldListStands() throws {
        let rig = try rig(), target = rig.program.target
        XCTAssertEqual(try take(Old(), rig), .pathsTaken(count: 8, depth: UInt8(PointerSearchSettings().depth)))
        let list = try XCTUnwrap(rig.work.paths.found), stop = ReadStop(), armed = Shared(true), size: UInt64
        do {
            let other = try Old(more: 20).handed(tempDir()), answer = Shared<LabReply?>(nil), isDone = DispatchSemaphore(value: 0), work = rig.work
            size = other.size
            target.onRead = { _ in if armed.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
            DispatchQueue.global().async {
                answer.value = try? work.answer(.takePaths(other))
                isDone.signal()
            }
            XCTAssertTrue(stop.waitUntilHeld())
            rig.work.cancel()
            stop.letGo()
            XCTAssertEqual(isDone.wait(timeout: .now() + 60), .success)
            XCTAssertEqual(answer.value, .refused(.cannotTake))
            XCTAssertTrue(rig.work.paths.found === list)
            XCTAssertEqual(open(size), 1, "this row's own, and no clone")

            // One that came while the call waited for its turn; the same cancel once more behind it does not count again.
            var since = rig.work.cancels
            rig.work.cancel()
            // #3687: it ends where it is, and not only when all of the list was looked at.
            let reads = Shared(0)
            target.onRead = { _ in reads.change { $0 += 1 } }
            XCTAssertEqual(try rig.work.answer(.takePaths(other), since: since), .refused(.cannotTake))
            XCTAssertEqual(reads.value, 0, "nothing of the program is read for it")
            since = rig.work.cancels
            rig.work.cancel(isAgain: true)
            rig.work.cancel(set: 3)
            XCTAssertEqual(try rig.work.answer(.takePaths(other), since: since), .pathsTaken(count: 28, depth: UInt8(PointerSearchSettings().depth)))
            XCTAssertGreaterThan(reads.value, 0, "one that is taken reads it")
        }
        XCTAssertEqual(open(size), 1, "the clone")
        XCTAssertEqual(rig.names(), [])
    }

    func testTheOrderOfALongListHearsACancel() throws {
        let rig = try rig()
        XCTAssertEqual(try take(Old(only: [], more: 70_000, from: 0, pages: 64), rig), .pathsTaken(count: 70_000, depth: UInt8(PointerSearchSettings().depth)))
        let results = try XCTUnwrap(rig.work.paths.found).results
        // It is asked once for each 4096 rows that are read, and from then on while it sorts.
        for last in [0, 17, 18] {
            var asked = 0
            XCTAssertTrue(PointerPathsHeld(results, in: [], isCancelled: { asked += 1; return asked > last }) == nil, "\(last)")
            XCTAssertEqual(asked, last + 1)
        }
        XCTAssertEqual(PointerPathsHeld(results, in: [], isCancelled: { false })?.count, 70_000)
    }

    func testForgettingLetsGoOfTheListOfAStartAndOfWhatACheckMadeOfIt() throws {
        let rig = try rig(), size = Shared<UInt64>(0)
        func taken(_ more: Int) throws {
            let old = try Old(more: more).handed(tempDir())
            size.value = old.size
            XCTAssertEqual(try rig.work.answer(.takePaths(old)), .pathsTaken(count: UInt64(8 + more), depth: UInt8(PointerSearchSettings().depth)))
        }
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten, "nothing is there")
        try taken(31)
        XCTAssertEqual(open(size.value), 1)
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertTrue(rig.work.paths.found == nil)
        XCTAssertEqual(open(size.value), 0)

        try taken(32)
        XCTAssertEqual(try check(rig), .started)
        XCTAssertEqual(rig.next(), Self.checked(40, 6))
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertTrue(rig.work.paths.found == nil, "what a check made of it")

        // While the check runs, also when its list is whole already.
        for moment in [Moment.begins, .isWhole] {
            try taken(33)
            let stop = hold(rig, at: moment)
            XCTAssertEqual(try check(rig), .started)
            XCTAssertTrue(stop.waitUntilHeld())
            XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
            stop.letGo()
            XCTAssertEqual(rig.next(), .checkStopped(.cancelled, limit: 0), "\(moment)")
            XCTAssertTrue(rig.work.paths.found == nil, "\(moment)")
            XCTAssertEqual(open(size.value), 0)
            (rig.work.paths.onChecking, rig.work.paths.onChecked) = ({}, {})
        }
        XCTAssertEqual(rig.names(), [])

        // A list of a search of this start is nobody else's, and a check of it neither.
        try rig.makeMap()
        XCTAssertEqual(try rig.work.answer(.pathsStart(Tool.wish(1_000_000))), .started)
        XCTAssertTrue(rig.next() != nil)
        let own = try XCTUnwrap(rig.work.paths.found)
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertTrue(rig.work.paths.found === own)
    }
}
