import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import XCTest

/// #3600: several sets of results in one tool. The memory is made up: pages of fives.
final class ProcessMemoryToolSetsTests: XCTestCase {
    private static let page: UInt64 = 0x4000, start: UInt64 = 0x10000
    private static let fives = LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US")
    private static let unknown = LabRule(.unknown, .int32, locale: "en_US"), same = LabRule(.same, .int32, locale: "en_US")
    private static func range(_ pages: Range<UInt64>) -> ScanRange { ScanRange(start: start + pages.lowerBound * page, end: start + pages.upperBound * page) }
    private static func first(_ set: UInt32, _ rule: LabRule = unknown, _ pages: Range<UInt64> = 0..<8) -> LabCall {
        .scanStart(rule, step: 0, .usual, range: range(pages), set: set)
    }

    /// 8 pages. A read can be held, and so can the pause of a repeated search.
    private final class Rig {
        let settings: ScanSettings
        private let held = Shared<LabWork?>(nil)
        var work: LabWork { held.value! }
        let hold = Shared<ReadStop?>(nil), pauses = Shared<[@Sendable () -> Void]>([])
        private let heard = Shared<[LabNews?]>([]), came = DispatchSemaphore(value: 0)

        init(_ folder: URL, disk: UInt64 = .max, keepsPauses: Bool = false, onBeside: @escaping @Sendable () -> Void = {}, freeSpace: @escaping @Sendable () -> UInt64 = { 1 << 50 }) throws {
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: ProcessMemoryToolSetsTests.start, size: 8 * ProcessMemoryToolSetsTests.page)
            calls.identity = { _ in one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { [hold] _, address, buffer in
                guard address >= entry.start, address + UInt64(buffer.count) <= entry.start + entry.size else { return (KERN_INVALID_ADDRESS, 0) }
                hold.change { stop in defer { stop = nil }; return stop }?.hold()
                for index in buffer.indices { buffer[index] = 5 }
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            var settings = ScanSettings(folder: folder, workers: 1, freeSpace: freeSpace)
            settings.pieceSize = 0x4000
            settings.limits.disk = disk
            (settings.repeatPause, settings.repeatRate) = (0.01, 1e12)
            if keepsPauses { settings.later = { [pauses] _, go in pauses.change { $0.append(go) } } }
            self.settings = settings
            held.value = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: settings, onBeside: onBeside) { [heard, came] news in
                heard.change { $0.append(news) }
                came.signal()
            }
        }

        /// The next word; nil: none in a minute, which is a fault.
        func next(line: UInt = #line) -> LabNews? {
            guard came.wait(timeout: .now() + 60) == .success else {
                XCTFail("no word", line: line)
                return nil
            }
            return heard.change { $0.isEmpty ? nil : $0.removeFirst() }
        }
        var isQuiet: Bool { heard.value.isEmpty }
        /// As the server does at the end of the tool, on another thread. It may wait for the search.
        func letGo() { DispatchQueue.global().async { [held] in held.value = nil } }
        /// A search to its end. What it says before that comes in `before`.
        @discardableResult
        func scan(_ call: LabCall, line: UInt = #line) throws -> (end: LabNews?, before: [LabNews]) {
            XCTAssertEqual(try work.answer(call), .started, line: line)
            var before: [LabNews] = [], news = next(line: line)
            while let one = news, !one.isEnd {
                before.append(one)
                news = next(line: line)
            }
            return (news, before)
        }
        /// The search stands in its first read until the test lets it go.
        func begin(_ call: LabCall, line: UInt = #line) throws -> ReadStop {
            let stop = ReadStop()
            hold.value = stop
            XCTAssertEqual(try work.answer(call), .started, line: line)
            XCTAssertTrue(stop.waitUntilHeld(), line: line)
            return stop
        }
        /// nil: refused.
        func rows(_ set: UInt32, base: UInt32 = 0) throws -> [UInt64]? {
            guard case .results(let rows) = try work.answer(.results(from: 0, count: 1000, base: base, set: set)) else { return nil }
            return rows.map(\.address)
        }
        var files: Int { settings.files.live }
    }

    private func isDone(_ news: LabNews?, _ set: UInt32, line: UInt = #line) {
        guard case .scanDone(_, set)? = news else { return XCTFail("no end of set \(set)", line: line) }
    }
    private func wait(line: UInt = #line, _ isSo: () -> Bool) {
        let end = Date(timeIntervalSinceNow: 60)
        while !isSo(), Date() < end { usleep(1000) }
        XCTAssertTrue(isSo(), "not in a minute", line: line)
    }
    private func isCancelled(_ news: LabNews?, _ set: UInt32, line: UInt = #line) {
        guard case .scanStopped(.cancelled, _, set)? = news else { return XCTFail("\(String(describing: news))", line: line) }
    }
    private static let gone = LabReply.refused(.setGone), busy = LabReply.refused(.alreadyScanning)

    // MARK: each its own

    func testTwoSetsKeepTheirResultsPagesAndCountingApart() throws {
        let rig = try Rig(tempDir())
        isDone(try rig.scan(Self.first(1, Self.fives, 0..<1)).end, 1)
        isDone(try rig.scan(Self.first(2, Self.fives, 3..<4)).end, 2)
        XCTAssertEqual(try rig.rows(1)?.first, Self.start)
        XCTAssertEqual(try rig.rows(2)?.first, Self.start + 3 * Self.page)
        isDone(try rig.scan(.scanNext(Self.fives, set: 1)).end, 1)
        XCTAssertEqual(try rig.rows(1)?.first, Self.start, "the first one's place, after a search elsewhere")
        XCTAssertEqual(try rig.work.answer(.scanUndo(set: 2)), .refused(.nothingToUndo), "the step back is the first one's")
        guard case .undone = try rig.work.answer(.scanUndo(set: 1)) else { return XCTFail("no step back") }
        XCTAssertEqual(try rig.rows(2, base: 2), nil, "the second one has had one search")
        XCTAssertEqual(try rig.work.answer(.forget(set: 1)), .forgotten)
        XCTAssertEqual(try rig.rows(1), [])
        XCTAssertEqual(try rig.rows(2)?.first, Self.start + 3 * Self.page)
    }

    func testForgetKeepsTheSetAndItsCounting() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(1))
        try rig.scan(.scanNext(Self.same))
        XCTAssertEqual(try rig.work.answer(.forget()), .forgotten)
        try rig.scan(Self.first(1))
        XCTAssertNil(try rig.rows(1, base: 1), "no number comes twice")
        XCTAssertNotNil(try rig.rows(1, base: 3))
    }

    // MARK: one search at a time

    func testASecondSetDoesNotSearchBesideAnother() throws {
        let rig = try Rig(tempDir(), keepsPauses: true)
        try rig.scan(Self.first(1))
        try rig.scan(Self.first(2))
        let stop = try rig.begin(.scanNext(Self.same, set: 1))
        XCTAssertEqual(try rig.work.answer(Self.first(2)), Self.busy)
        XCTAssertEqual(try rig.work.answer(.scanNext(Self.same, set: 2)), Self.busy)
        XCTAssertEqual(try rig.work.answer(.forget(set: 1)), Self.busy)
        XCTAssertEqual(try rig.work.answer(.scanUndo(set: 1)), Self.busy)
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish())), Self.busy)
        XCTAssertNotNil(try rig.rows(2), "reading goes on")
        let telling: UInt32? = if case .progress(_, _, let set)? = rig.work.telling { set } else { nil }
        XCTAssertEqual(telling, 1, "the news say whose it is")
        stop.letGo()
        isDone(rig.next(), 1)

        // Between two runs: the pause is in the hands of the test.
        XCTAssertEqual(try rig.work.answer(.scanNext(Self.same, repeats: true, set: 2)), .started)
        guard case .repeated(_, 2)? = rig.next() else { return XCTFail("no run") }
        let end = Date(timeIntervalSinceNow: 60)
        while rig.pauses.value.isEmpty, Date() < end { usleep(1000) }
        XCTAssertEqual(try rig.work.answer(Self.first(1)), Self.busy)
        XCTAssertEqual(try rig.work.answer(.scanNext(Self.same, set: 1)), Self.busy)
        rig.work.cancel(set: 2)
        rig.pauses.change { all in defer { all = [] }; return all }.forEach { $0() }
        isDone(rig.next(), 2)
        isDone(try rig.scan(.scanNext(Self.same, set: 1)).end, 1)
    }

    /// #3601 (sec-1, N1): the search asks for the others under its own lock. The last one that lets go of them there would wait for itself.
    func testASearchEndsWhenTheToolLetsGoWhileItAsksForTheOthers() throws {
        let inside = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), isFirst = Shared(true)
        let rig = try Rig(tempDir(), onBeside: {
            guard isFirst.change({ one in defer { one = false }; return one }) else { return }
            inside.signal()
            _ = goOn.wait(timeout: .now() + 60)
        })
        XCTAssertEqual(try rig.work.answer(Self.first(1)), .started)
        XCTAssertEqual(inside.wait(timeout: .now() + 60), .success)
        weak var work: LabWork?, sets: LabSets?
        autoreleasepool { (work, sets) = (rig.work, rig.work.sets) }
        rig.letGo()
        wait { work == nil }
        XCTAssertTrue(sets != nil)
        goOn.signal()
        isCancelled(rig.next(), 1)
        wait { sets == nil }
        XCTAssertEqual(rig.files, 0)
    }

    /// Also between two runs of a repeated one. And nothing keeps the sets after the end.
    func testASearchHoldsTheSetsUntilItIsOverAndNoLonger() throws {
        let rig = try Rig(tempDir())
        weak var sets: LabSets?
        let stop = try rig.begin(Self.first(1))
        autoreleasepool { sets = rig.work.sets }
        weak var work: LabWork?
        autoreleasepool { work = rig.work }
        rig.letGo()
        wait { work == nil }
        XCTAssertTrue(sets != nil, "the search is not over")
        stop.letGo()
        isCancelled(rig.next(), 1)
        wait { sets == nil }

        let other = try Rig(tempDir(), keepsPauses: true)
        isDone(try other.scan(Self.first(1)).end, 1)
        XCTAssertEqual(try other.work.answer(.scanNext(Self.same, repeats: true)), .started)
        guard case .repeated? = other.next() else { return XCTFail("no run") }
        wait { !other.pauses.value.isEmpty }
        autoreleasepool { sets = other.work.sets }
        other.letGo()
        wait {
            // Each pause is cut into parts, and after each it looks whether it was stopped.
            other.pauses.change { all in defer { all = [] }; return all }.forEach { $0() }
            return !other.isQuiet
        }
        guard let end = other.next(), end.isEnd else { return XCTFail("no end") }
        wait { sets == nil }
        XCTAssertEqual(other.files, 0)
    }

    func testACancelWithANumberEndsOnlyTheSearchOfThatSet() throws {
        let rig = try Rig(tempDir())
        for (number, isOver) in [(2, false), (1, true), (0, true)] as [(UInt32, Bool)] {
            let stop = try rig.begin(Self.first(1))
            rig.work.cancel(set: number)
            stop.letGo()
            if isOver { XCTAssertEqual(rig.next(), .scanStopped(.cancelled, limit: 0, set: 1), "\(number)") } else { isDone(rig.next(), 1) }
        }
    }

    /// The server says it twice: at once, and behind the calls before it.
    func testTheServerKeepsTheNumberOfACancelBothTimes() throws {
        let practice = try PracticeRig(), port = try practice.readPort()
        defer { practice.end() }
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let made = facts, hold = Shared<ReadStop?>(ReadStop()), stop = try XCTUnwrap(hold.value)
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in made }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir(), progress: 60, settings: {
            $0.freeSpace = {
                hold.change { stop in defer { stop = nil }; return stop }?.hold()
                return 1 << 50
            }
        })
        try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened = try rig.next() else { return XCTFail("not opened") }
        rig.say(.call(1, .scanStart(Self.unknown, step: 0, RegionFilter(), set: 1)))
        XCTAssertEqual(try rig.next(), .reply(1, .started))
        XCTAssertTrue(stop.waitUntilHeld())
        rig.say(.cancel(set: 2))
        rig.say(.call(2, .results(from: 0, count: 1, set: 1)))
        XCTAssertEqual(try rig.next(), .reply(2, .results([])), "the cancel came before this")
        stop.letGo()
        guard case .news(.scanDone(_, 1))? = try rig.next() else { return XCTFail("another set's cancel ended it") }
    }

    // MARK: numbers

    /// sec-1, C2.
    func testANumberThatWasSentIsUsedAlsoWhenTheStartWasRefused() throws {
        let rig = try Rig(tempDir()), noStep = LabCall.scanStart(Self.unknown, step: 3, .usual, set: 5)
        try rig.scan(Self.first(2))
        let stop = try rig.begin(.scanNext(Self.same, set: 2))
        XCTAssertEqual(try rig.work.answer(Self.first(3)), Self.busy)
        stop.letGo()
        isDone(rig.next(), 2)
        XCTAssertEqual(try rig.work.answer(Self.first(3)), Self.gone, "no set was made, and the number is used")
        isDone(try rig.scan(Self.first(4)).end, 4)
        XCTAssertEqual(try rig.work.answer(noStep), .refused(.badStep))
        XCTAssertEqual(try rig.work.answer(.results(from: 0, count: 1, set: 5)), Self.gone, "a refused start leaves no set")
        XCTAssertEqual(try rig.work.answer(Self.first(5)), Self.gone)
        // A set that is there stays there.
        XCTAssertEqual(try rig.work.answer(.scanStart(Self.unknown, step: 3, .usual, set: 4)), .refused(.badStep))
        XCTAssertNotNil(try rig.rows(4))
        for never in [0, 9] as [UInt32] {
            for call in [LabCall.scanNext(Self.same, set: never), .scanUndo(set: never), .results(from: 0, count: 1, set: never)] {
                XCTAssertEqual(try rig.work.answer(call), Self.gone, "\(never)")
            }
        }
    }

    func testADroppedSetEndsItsSearchAndNoLateCallWakesIt() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(1))
        try rig.scan(Self.first(2))
        XCTAssertEqual(rig.files, 2)
        let stop = try rig.begin(.scanNext(Self.same, set: 2))
        XCTAssertEqual(try rig.work.answer(.dropSet(2)), .forgotten)
        XCTAssertEqual(try rig.work.answer(Self.first(3)), Self.busy, "its search stands in a read still")
        stop.letGo()
        XCTAssertEqual(rig.next(), .scanStopped(.cancelled, limit: 0, set: 2))
        XCTAssertEqual(rig.files, 1, "the disk is free")
        for late in [Self.first(2), .scanNext(Self.same, set: 2), .scanUndo(set: 2), .results(from: 0, count: 1, set: 2)] {
            XCTAssertEqual(try rig.work.answer(late), Self.gone)
        }
        for none in [2, 99] as [UInt32] { XCTAssertEqual(try rig.work.answer(.dropSet(none)), .forgotten) }
        XCTAssertTrue(rig.isQuiet, "the end is told once")
        isDone(try rig.scan(Self.first(4)).end, 4)
        XCTAssertNotNil(try rig.rows(1)?.first)
    }

    // MARK: one limit for all

    func testTheSearchThatRunsMakesRoomFromItsOwnStepsOnly() throws {
        // A search for all of the 8 pages takes 8 pages of the disk.
        let limit = 24 * Self.page, rig = try Rig(tempDir(), disk: limit)
        isDone(try rig.scan(Self.first(1)).end, 1)
        isDone(try rig.scan(Self.first(2)).end, 2)
        isDone(try rig.scan(.scanNext(Self.same, set: 2)).end, 2)
        let more = try rig.scan(.scanNext(Self.same, set: 2))
        isDone(more.end, 2)
        XCTAssertEqual(more.before, [.forgot([1], set: 2)], "its own oldest one")
        XCTAssertNotNil(try rig.rows(1, base: 1))

        // Full by the others: it ends, and they are whole.
        XCTAssertEqual(try rig.scan(Self.first(3)).end, .scanStopped(.disk, limit: limit, set: 3))
        XCTAssertNotNil(try rig.rows(1, base: 1)?.first)
        for base in [2, 3] as [UInt32] { XCTAssertNotNil(try rig.rows(2, base: base)?.first) }
        XCTAssertEqual(rig.files, 3)

        // One that is dropped while it searches makes room at once.
        let stop = try rig.begin(Self.first(3))
        XCTAssertEqual(try rig.work.answer(.dropSet(1)), .forgotten)
        stop.letGo()
        isDone(rig.next(), 3)
    }

    /// sec-1, C4.
    func testWhatLiesBesideCanBeOverTheLimit() throws {
        let over: [(String, ScanBeside)] = [("disk", ScanBeside(disk: .max)), ("memory", ScanBeside(memory: .max)), ("kept", ScanBeside(kept: .max)),
                                            ("a little", ScanBeside(disk: ScanLimits().disk + 1))]
        for (what, beside) in over {
            let held = Shared(ScanBeside())
            let target = FakeTarget([(Self.start, [UInt8](repeating: 5, count: 8 * Int(Self.page)))])
            let session = ScanSession(memory: target, settings: scanSettings(tempDir())) { held.value }
            XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
            for _ in 0..<3 { XCTAssertEqual(try next(session, scanRule(.same)), .done) }
            XCTAssertEqual(session.kept, [1, 2, 3, 4])
            let freed = session.shelf.trim(ScanLimits(), beside: beside, chosen: nil)
            XCTAssertEqual(freed.count, what == "memory" && session.held.memory == 0 ? 0 : 2, what)
            XCTAssertEqual(session.kept.suffix(2), [3, 4], "\(what): the last two stay")
            held.value = beside
            if what == "disk" { XCTAssertEqual(try next(session, scanRule(.same)), .stopped(.disk(limit: ScanLimits().disk))) }
            XCTAssertNotNil(session.result)
        }
    }

    func testSmallSetsShareWhatIsTheirs() throws {
        let target = FakeTarget([(Self.start, [UInt8](repeating: 5, count: 8 * Int(Self.page)))])
        var settings = scanSettings(tempDir())
        settings.limits.disk = 32 * Self.page
        let sets = LabSets(LabSets.Source(pageSize: target.pageSize, regions: { _ throws(ReadFault) in try target.regions() },
                                          read: { address, buffer throws(ReadFault) in try target.read(address, into: buffer) }),
                           settings: settings, small: (disk: 16 * Self.page, memory: 1 << 20))
        func one(_ number: UInt32, isSmall: Bool) throws -> ScanSession { try XCTUnwrap(sets.make(number, isSmall: isSmall)).session }
        let a = try one(1, isSmall: true), b = try one(2, isSmall: true), large = try one(3, isSmall: false), last = try one(4, isSmall: true)
        XCTAssertEqual(try first(a, scanRule(.unknown)), .done)
        XCTAssertEqual(try first(b, scanRule(.unknown)), .done)
        XCTAssertEqual(try next(b, scanRule(.same)), .stopped(.disk(limit: 16 * Self.page)), "the small ones are full")
        XCTAssertEqual(try first(large, scanRule(.unknown)), .done)
        XCTAssertEqual(try next(large, scanRule(.same)), .done, "the others are not")
        sets.drop(2)
        XCTAssertEqual(try first(last, scanRule(.unknown)), .done, "8 pages are left of both")
        sets.drop(1)
        XCTAssertEqual(try next(large, scanRule(.same)), .done)
        XCTAssertEqual(large.held.disk, 24 * Self.page)
        XCTAssertEqual(try next(last, scanRule(.same)), .stopped(.disk(limit: 16 * Self.page)), "room in its share, and none in all")
    }

    /// Counted in this process: a set more may not run into the 256 that macOS gives.
    func testTwentySetsWithManySearchesKeepTheirFilesFarBelowTheLimit() throws {
        func open() -> Int { (0..<2048 as Range<Int32>).count { fcntl($0, F_GETFD) != -1 } }
        let before = open(), rig = try Rig(tempDir())
        for set in 1...UInt32(LabWire.mostSets) {
            isDone(try rig.scan(Self.first(set, Self.unknown, 0..<1)).end, set)
            for _ in 0..<11 { isDone(try rig.scan(.scanNext(Self.same, set: set)).end, set) }
        }
        XCTAssertGreaterThanOrEqual(rig.files, ScanShelf.mostOfAll, "each search has a file, or this row says nothing")
        XCTAssertLessThanOrEqual(rig.files, ScanShelf.mostOfAll + 2 * LabWire.mostSets)
        XCTAssertLessThan(open() - before, 256)
        XCTAssertNotNil(try rig.rows(1, base: 1), "nothing of the first set made room for the others")
        XCTAssertEqual(try rig.work.answer(Self.first(21)), .refused(.tooManySets))
        XCTAssertEqual(try rig.work.answer(.dropSet(7)), .forgotten)
        isDone(try rig.scan(Self.first(22, Self.unknown, 0..<1)).end, 22)
        rig.work.clear()
        XCTAssertEqual(rig.files, 0)
        XCTAssertLessThan(open() - before, ScanShelf.mostOfAll)
    }

    // MARK: threads

    /// sec-1, C3: a write holds the lock of its search and asks for what lies beside it; the others hold no lock while they ask the search.
    func testCancelTellingAndClearWhileASearchWrites() throws {
        let rig = try Rig(tempDir(), freeSpace: { usleep(50); return 1 << 50 })
        try rig.scan(Self.first(1))
        let isOver = Shared(false), left = DispatchGroup(), work = rig.work
        let acts: [@Sendable () -> Void] = [{ _ = work.telling }, { work.cancel(set: 99) }, { work.cancel(set: 2) }, { work.clear() }, { work.cancel() }]
        for (index, act) in acts.enumerated() {
            left.enter()
            Thread.detachNewThread {
                while !isOver.value {
                    act()
                    usleep(index < 2 ? 20 : 2000)
                }
                left.leave()
            }
        }
        for round in 0..<40 {
            guard try rig.scan(Self.first(2)).end != nil else {
                XCTFail("it hangs in round \(round)")
                break
            }
        }
        isOver.value = true
        XCTAssertEqual(left.wait(timeout: .now() + 60), .success, "a thread hangs")
        isDone(try rig.scan(Self.first(2)).end, 2)
    }

    // MARK: the wire

    func testEachCallAndNewsSaysItsSetBothWays() throws {
        let hits = LabHits(count: 1, notReadBytes: 2, dropped: 3)
        let calls: [LabCall] = [.scanStart(Self.fives, step: 4, .usual, range: Self.range(0..<1), set: 2, isSmall: true), .scanStart(Self.fives, step: 4, .usual, set: .max),
                                .scanNext(Self.fives, base: 7, repeats: true, set: 3), .scanUndo(set: 4), .results(from: 5, count: 6, base: 7, set: 8), .forget(set: 9), .dropSet(10)]
        let news: [LabNews] = [.progress(done: 1, all: 2, set: 3), .scanDone(hits, set: 4), .scanStopped(.disk, limit: 5, set: 6), .repeated(hits, set: 7), .forgot([1, 2], set: .max)]
        let all = calls.map { LabMessage.call(1, $0) } + news.map(LabMessage.news) + [.cancel(set: 0), .cancel(set: .max), .reply(1, .refused(.setGone)), .reply(2, .refused(.tooManySets))]
        var decoder = LabDecoder(longest: LabWire.longestReply), got: [LabMessage] = []
        decoder.push(all.flatMap(LabWire.frame))
        while let message = try decoder.next() { got.append(message) }
        XCTAssertEqual(got, all)
    }

    func testZeroIsNoSet() throws {
        let hits = LabHits(count: 1, notReadBytes: 2, dropped: 3)
        let calls: [LabCall] = [.scanStart(Self.fives, step: 4, .usual, set: 0), .scanNext(Self.fives, set: 0), .scanUndo(set: 0), .results(from: 0, count: 1, set: 0), .forget(set: 0), .dropSet(0)]
        let news: [LabNews] = [.progress(done: 1, all: 2, set: 0), .scanDone(hits, set: 0), .scanStopped(.disk, limit: 5, set: 0), .repeated(hits, set: 0), .forgot([1], set: 0)]
        XCTAssertTrue(calls.allSatisfy { !$0.fits })
        for message in calls.map({ LabMessage.call(1, $0) }) + news.map(LabMessage.news) {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(LabWire.frame(message))
            XCTAssertThrowsError(try decoder.next())
        }
    }

    // MARK: Prosper's side

    func testTheQuestionsAndNewsOfTheSessionCarryTheNumber() throws {
        let asks: [(MemoryAsk, LabCall)] = [(.undo(set: 2), .scanUndo(set: 2)), (.forget(set: 3), .forget(set: 3)), (.drop(set: 4), .dropSet(4)),
                                            (.rows(from: 1, count: 2, base: 3, set: 5), .results(from: 1, count: 2, base: 3, set: 5))]
        for (ask, call) in asks { XCTAssertEqual(try LabCall.of(ask), call) }
        let search = MemorySearch(try scanRule(.exact, "5"), step: 4, area: ScanArea(), fields: ScanFields(), locale: Locale(identifier: "en_US"))
        guard case .scanStart(_, _, _, _, _, 6, true) = try LabCall.of(.first(search, set: 6, isSmall: true)), case .scanNext(_, _, _, 7) = try LabCall.of(.next(search, set: 7)) else {
            return XCTFail("a search without its set")
        }
        for none in [0, -1, .max] { XCTAssertThrowsError(try LabCall.of(.drop(set: none))) { XCTAssertEqual($0 as? MemoryNo, .setGone) } }
        let hits = LabHits(count: 1, notReadBytes: 0, dropped: 0)
        let news: [(LabNews, MemoryNews)] = [(.progress(done: 1, all: 2, set: 3), .progress(done: 1, all: 2, set: 3)), (.scanDone(hits, set: 4), .done(found: 1, set: 4)),
                                             (.repeated(hits, set: 5), .repeated(found: 1, set: 5)), (.forgot([1], set: 6), .forgot([1], set: 6))]
        for (said, want) in news { XCTAssertEqual(MemoryNews(.news(said)), want) }
        for why in LabStop.allCases {
            guard case .stopped(_, _, 7) = MemoryNews(.news(.scanStopped(why, limit: 5, set: 7))) else { return XCTFail("\(why) without its set") }
        }
    }

    /// sec-1, C1: a set whose end is lost would keep its memory for as long as the tool lives.
    func testADropIsHeardAlsoWhenAllPlacesAreTaken() throws {
        let tool = ProcessMemoryToolClientTests.MadeUp(), said = Shared<[Result<MemoryAnswer, MemoryNo>]>([])
        try tool.open()
        for number in 1...UInt32(LabWire.mostOpen) {
            tool.client.call(.scanUndo()) { _ in }
            XCTAssertEqual(try tool.next(), .call(number, .scanUndo()))
        }
        let places = UInt32(LabWire.mostOpen), isBusy = expectation(description: "busy"), isGone = expectation(description: "gone")
        tool.client.ask(.drop(set: 5)) { answer in
            said.change { $0.append(answer) }
            isGone.fulfill()
        }
        tool.client.ask(.forget(set: 5)) {
            XCTAssertEqual($0, .failure(.busy), "all else is refused as ever")
            isBusy.fulfill()
        }
        wait(for: [isBusy], timeout: 60)
        XCTAssertEqual(said.value.count, 0, "busy is no answer to it")
        tool.say([.reply(1, .refused(.nothingToUndo))])
        XCTAssertEqual(try tool.next(), .call(places + 1, .dropSet(5)))
        XCTAssertEqual(said.value.count, 0, "sent is not heard")
        tool.say([.reply(places + 1, .forgotten)])
        wait(for: [isGone], timeout: 60)
        XCTAssertEqual(said.value, [.success(.forgotten)])

        // And when the tool goes first, the one that waits hears of that.
        let isOver = expectation(description: "over")
        tool.client.call(.scanUndo()) { _ in }
        XCTAssertEqual(try tool.next(), .call(places + 2, .scanUndo()))
        tool.client.ask(.drop(set: 6)) {
            XCTAssertEqual($0, .failure(.over))
            isOver.fulfill()
        }
        tool.close()
        wait(for: [isOver], timeout: 60)
    }

    func testTheClientSendsACancelWithItsNumber() throws {
        let tool = ProcessMemoryToolClientTests.MadeUp()
        try tool.open()
        for none in [0, -1, .max] { tool.client.cancel(set: none) }
        tool.client.cancel(set: 3)
        XCTAssertEqual(try tool.next(), .cancel(set: 3), "a number that is none is not sent as the one for all")
        tool.client.cancel()
        XCTAssertEqual(try tool.next(), .cancel(set: 0))
        tool.close()
    }
}
