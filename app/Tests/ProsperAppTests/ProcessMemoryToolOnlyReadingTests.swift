import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProcessMemoryToolQuestion
import ProsperAppStageCore
import XCTest

/// #3559: the tool started as only reading: what it asks, what it answers, and that each end still works without a hand. The program is the
/// practice program this test started, its port the practice program's own; the texts come from a made-up memory.
final class ProcessMemoryToolOnlyReadingTests: XCTestCase {
    private final class Rig {
        let practice: PracticeRig, rig: LabToolRig, asker: LabToolRig.Asker, target: LabTarget
        let ends = Shared<(@Sendable () -> Void)?>(nil), writers = Shared(0)
        /// The made-up memory for the texts. Its first read waits at `stop` while `holds`.
        let memory = FakeTarget(pages: 2), stop = ReadStop(), holds = Shared(false)
        private let port: mach_port_t, rights: Int

        init(_ folder: URL, reach: LabReach = .onlyReading, says answer: LabToolRig.Asker.Answer = .read, clock: Clock? = nil) throws {
            let practice = try PracticeRig(), ends = ends, writers = writers, memory = memory, stop = stop, holds = holds
            (self.practice, asker) = (practice, LabToolRig.Asker(answer))
            var facts = LabToolRig.facts
            (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
            let now = facts, port = try practice.readPort()
            (self.port, rights) = (port, PracticeRig.rights(port))
            target = LabTarget(pid: now.pid, unique: now.unique, version: now.version, path: LabToolRig.target.path)
            for (offset, byte) in "Hello one".utf8.enumerated() { memory.put(byte, at: 0x10010 + UInt64(offset)) }
            memory.onRead = { _ in if holds.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
            var system = LabToolRig.system { _ in
                clock?.pass(clock?.whileMacOSAsks.value ?? 0)
                return (KERN_SUCCESS, port)
            }
            clock?.put(into: &system)
            system.look = { _ in now }
            system.watch = { _, end in ends.value = end; return LabWatch(nil) }
            // A hand that was made all the same could change the program, so that the row sees it.
            system.controlPort = { _ in (KERN_SUCCESS, practice.controlPort()) }
            system.writer = { port, target throws(TargetRefusal) in
                writers.change { $0 += 1 }
                return try MachWriter(port: port, expecting: target)
            }
            system.textSource = { _ in
                MemoryTextsJob.Source(memory: memory, map: { _, _ throws(ReadFault) in
                    MachMap(regions: try memory.regions().map { MachRegion(memory: $0, protection: 3, tag: 1) }, isWhole: true)
                })
            }
            rig = try LabToolRig(system, asker: asker, folder: folder, limits: { $0.leave = 60 })
            try rig.open(target, reach: reach)
        }

        /// The next word but how far the look is.
        func next() throws -> LabMessage? {
            while true {
                let word = try rig.next()
                if case .news(.textsProgress)? = word { continue }
                return word
            }
        }
        func opened(file: StaticString = #filePath, line: UInt = #line) throws {
            guard case .opened? = try next() else { throw MemoryPracticeTests.Trouble(description: "not opened") }
            XCTAssertTrue(rig.server.hand == nil, "no hand", file: file, line: line)
        }
        func ask(_ number: UInt32, _ call: LabCall) throws -> LabReply? {
            rig.say(.call(number, call))
            guard case .reply(number, let reply)? = try next() else { return nil }
            return reply
        }
        /// A look for texts that stands in its first read.
        func looksForTexts() throws {
            holds.value = true
            XCTAssertEqual(try ask(1, .textsStart(MemoryTextsWish(number: 1))), .started)
            XCTAssertTrue(stop.waitUntilHeld())
        }
        /// The last word, the end, and the port given back.
        func assertOver(_ last: LabMessage?, file: StaticString = #filePath, line: UInt = #line) throws {
            let word = try next()
            XCTAssertEqual(word, last, file: file, line: line)
            guard word == last else { throw MemoryPracticeTests.Trouble(description: "another word, so no end to wait for") }
            assertEnded(.done, file: file, line: line)
        }
        func assertEnded(_ exit: StageExit, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(rig.ended(), exit, file: file, line: line)
            stop.letGo()
            XCTAssertTrue(rig.waitFor { PracticeRig.rights(self.port) == self.rights - 1 }, "the port is back", file: file, line: line)
            XCTAssertEqual([rig.ports.value, rig.controls.value, writers.value], [1, 0, 0], file: file, line: line)
        }
        func end() { stop.letGo(); rig.close(); practice.end() }
    }

    /// #3560: a clock that stands until the row moves it, and alarms that ring when the row says so.
    private final class Clock: Sendable {
        struct Alarm: Sendable { let left: UInt64, ring: @Sendable () -> Void }
        static let minute: UInt64 = 60_000_000_000
        let now = Shared<UInt64>(5), looks = Shared(0), alarms = Shared<[Alarm]>([])
        /// Minutes that pass while the port is asked for.
        let whileMacOSAsks = Shared<UInt64>(0)
        func put(into system: inout LabSystem) {
            let now = now, looks = looks, alarms = alarms
            system.clock = {
                looks.change { $0 += 1 }
                return now.value
            }
            system.alarm = { left, queue, body in
                alarms.change { $0.append(Alarm(left: left) { queue.async(execute: body) }) }
                return LabAlarm(nil)
            }
        }
        func pass(_ minutes: UInt64) { now.change { $0 += minutes * Self.minute } }
        func ring() { alarms.value.last?.ring() }
        /// Minutes each alarm was set for.
        var set: [UInt64] { alarms.value.map { $0.left / Self.minute } }
    }

    // MARK: the calls

    /// Every call there is. Two switches without a default: a new call compiles here only with a kind of its own, and each kind is sent.
    private enum Kind: CaseIterable {
        case regions, readMany, scanStart, scanNext, scanUndo, forget, results, askToChange, takeBack, change, hold, letGo, modulesStamp, modules, pause, goOn
        case mapStart, pathsStart, pathsAnswer, paths, textsStart, texts, textsStop, dropSet, handMap, handPaths, takeStart, takePaths, checkPaths, letGoStarts, pathsGoOn
        init(_ call: LabCall) {
            self = switch call {
            case .regions: .regions
            case .readMany: .readMany
            case .scanStart: .scanStart
            case .scanNext: .scanNext
            case .scanUndo: .scanUndo
            case .forget: .forget
            case .dropSet: .dropSet
            case .results: .results
            case .askToChange: .askToChange
            case .takeBack: .takeBack
            case .change: .change
            case .hold: .hold
            case .letGo: .letGo
            case .modulesStamp: .modulesStamp
            case .modules: .modules
            case .pause: .pause
            case .goOn: .goOn
            case .mapStart: .mapStart
            case .pathsStart: .pathsStart
            case .pathsAnswer: .pathsAnswer
            case .paths: .paths
            case .textsStart: .textsStart
            case .textsStop: .textsStop
            case .texts: .texts
            case .handMap: .handMap
            case .handPaths: .handPaths
            case .takeStart: .takeStart
            case .takePaths: .takePaths
            case .checkPaths: .checkPaths
            case .pathsGoOn: .pathsGoOn
            case .letGoStarts: .letGoStarts
            }
        }
        /// Each one that would be done with a yes for changing: `place` has 111,111.
        func call(_ place: UInt64, _ start: LabHanded) -> LabCall {
            let rule = LabRule(.exact, .int32, first: "111111", locale: "en_US"), new = littleEndian(Int32(5))
            return switch self {
            case .regions: .regions(.usual, from: 0)
            case .readMany: .readMany([LabPiece(address: place, count: 4)])
            case .scanStart: .scanStart(rule, step: 0, .usual)
            case .scanNext: .scanNext(rule)
            case .scanUndo: .scanUndo()
            case .forget: .forget()
            case .dropSet: .dropSet(1)
            case .results: .results(from: 0, count: 1)
            case .askToChange: .askToChange
            case .takeBack: .takeBack
            case .change: .change([MemoryChange(address: place, new: new, expected: littleEndian(Int32(111_111)))])
            case .hold: .hold([MemoryHold(id: 1, address: place, bytes: new)])
            case .letGo: .letGo([1])
            case .modulesStamp: .modulesStamp
            case .modules: .modules(from: 0)
            case .pause: .pause
            case .goOn: .goOn
            case .mapStart: .mapStart(MemoryMapWish())
            case .pathsStart: .pathsStart(MemoryPathsWish(target: place))
            case .pathsAnswer: .pathsAnswer(1, goOn: true)
            case .paths: .paths(from: 0, count: 1, bytes: 4)
            case .textsStart: .textsStart(MemoryTextsWish(number: 1))
            case .texts: .texts(number: 1, from: 0, count: 10)
            case .textsStop: .textsStop(keeps: true)
            case .handMap: .handMap(place)
            case .handPaths: .handPaths
            case .takeStart: .takeStart(1, address: place, start)
            case .takePaths: .takePaths(start)
            case .checkPaths: .checkPaths(place)
            case .pathsGoOn: .pathsGoOn()
            case .letGoStarts: .letGoStarts(restToo: true)
            }
        }
    }

    func testOfAllCallsExactlyFiveAreAnswered() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        let place = try it.practice.address("i32")
        let start = try LabHanded.madeUp(tempDir())
        var answered: [Kind] = []
        for (at, kind) in Kind.allCases.enumerated() {
            let call = kind.call(place, start)
            XCTAssertEqual(Kind(call), kind)
            XCTAssertTrue(call.fits && call.makesSense, "\(kind): refused for what it is, not for how it is asked")
            let reply = try XCTUnwrap(try it.ask(UInt32(at + 1), call), "\(kind)")
            if reply == .refused(.onlyReading) { continue }
            answered.append(kind)
            switch (kind, reply) {
            case (.regions, .regions(let list)): XCTAssertGreaterThan(list.count, 0)
            case (.readMany, .pieces(let pieces)): XCTAssertEqual(pieces, [littleEndian(Int32(111_111))])
            case (.textsStart, .started): XCTAssertEqual(try it.next(), .news(.textsFound(MemoryTextsFound(number: 1, count: 1, end: .done))))
            case (.texts, .texts(let page)): XCTAssertEqual(page.count, 1)
            case (.textsStop, .heard): break
            default: XCTFail("\(kind): \(reply)")
            }
        }
        XCTAssertEqual(answered, [.regions, .readMany, .textsStart, .texts, .textsStop])
        XCTAssertEqual([it.rig.ports.value, it.rig.controls.value, it.writers.value, it.asker.asked.value.count], [1, 0, 0, 1], "one port, for reading, and one question")
        XCTAssertTrue(it.rig.server.hand == nil)
        XCTAssertEqual(try it.practice.child.ask("say i32").split(separator: " ").last, "111111", "nothing was changed, and it runs")
    }

    /// The same rig as the lab: there the calls come through, so the row above is no row about a broken rig.
    func testTheLabStillHasItsHand() throws {
        let it = try Rig(tempDir(), reach: .lab, says: .change)
        defer { it.end() }
        guard case .opened? = try it.next() else { return XCTFail("not opened") }
        XCTAssertEqual(try it.next(), .news(.mayChange(.yes)))
        XCTAssertFalse(it.rig.server.hand == nil)
        XCTAssertEqual(try it.ask(1, Kind.change.call(try it.practice.address("i32"), try LabHanded.madeUp(tempDir()))), .changed([.written(old: littleEndian(Int32(111_111)))]))
        XCTAssertEqual(it.rig.controls.value, 1)
    }

    // MARK: the yes

    func testAMadeUpYesForChangingIsANoBeforeAnyPort() throws {
        for (reach, says, isOpened) in [(LabReach.onlyReading, LabToolRig.Asker.Answer.change, false), (.onlyReading, .read, true), (.lab, .change, true)] {
            let asker = LabToolRig.Asker(says), rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
            try rig.open(reach: reach)
            // The made-up system gives no port, so a yes that counts ends there.
            XCTAssertEqual(try rig.next(), .failed(isOpened ? .notAllowed : .no), "\(reach) \(says)")
            XCTAssertEqual(rig.ended(), .done)
            XCTAssertEqual([rig.ports.value, rig.controls.value], [isOpened ? 1 : 0, 0], "\(reach) \(says)")
            XCTAssertEqual(asker.asked.value.map(\.reach), [reach], "the question knows it")
        }
    }

    // MARK: each end, without a hand

    func testStopEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        it.rig.say(.stop)
        try it.assertOver(.stopped)
    }

    func testThePipesEndEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        it.rig.close()
        it.assertEnded(.done)
    }

    func testABrokenWordEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        it.rig.say(.opened(pageSize: 1))
        it.assertEnded(.broken)
    }

    func testTheProgramsEndEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        it.ends.value?()
        try it.assertOver(.failed(.targetEnded))
    }

    /// #3564: a tool that only reads takes a form and a kind of memory.
    func testALookOfOneFormAndKind() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        for (number, forms, count) in [(1, .utf16, 0), (2, .utf8, 1)] as [(UInt32, TextForms, UInt64)] {
            let wish = MemoryTextsWish(number: number, forms: forms, memory: .own, filter: .all, least: 5, typed: "")
            XCTAssertEqual(try it.ask(number, .textsStart(wish)), .started)
            XCTAssertEqual(try it.next(), .news(.textsFound(MemoryTextsFound(number: number, count: count, end: .done))))
        }
    }

    func testStopWhileTextsAreLookedForEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        try it.looksForTexts()
        it.rig.say(.stop)
        try it.assertOver(.stopped)
    }

    func testThePipesEndWhileTextsAreLookedForEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        try it.looksForTexts()
        it.rig.close()
        it.assertEnded(.done)
    }

    /// The look itself finds the program gone, before the watch says so.
    func testALookForTextsThatFindsTheProgramGoneEndsIt() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        try it.looksForTexts()
        it.memory.end()
        it.stop.letGo()
        try it.assertOver(.failed(.targetEnded))
    }

    /// `cancel` ends the look and not the tool.
    func testCancelEndsTheLookAndTheToolGoesOn() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        try it.looksForTexts()
        it.rig.say(.cancel())
        // Its answer comes behind the cancel, so that is heard before the read goes on.
        XCTAssertEqual(try it.ask(2, .texts(number: 1, from: 0, count: 1)), .refused(.textsGone), "nothing is found yet")
        it.stop.letGo()
        guard case .news(.textsFound(let found))? = try it.next() else { return XCTFail("no end of the look") }
        XCTAssertEqual(found.end, .cancelled)
        XCTAssertEqual(try it.ask(3, .textsStop(keeps: false)), .heard)
    }

    // MARK: ten minutes without a call (#3560)

    func testEachCallStartsTheTenMinutesAnew() throws {
        XCTAssertEqual(LabServerLimits().unused, 10 * Clock.minute)
        let clock = Clock(), it = try Rig(tempDir(), clock: clock)
        defer { it.end() }
        try it.opened()
        XCTAssertEqual(clock.set, [10])
        clock.pass(9)
        XCTAssertEqual(try it.ask(1, .textsStop(keeps: true)), .heard)
        clock.pass(9)
        XCTAssertEqual(clock.set, [10], "a call sets no alarm")
        clock.ring()
        XCTAssertTrue(it.rig.waitFor { clock.set.count == 2 || it.rig.exit.value != nil })
        XCTAssertEqual(clock.set, [10, 1], "what is left since the call")
        clock.pass(1)
        clock.ring()
        try it.assertOver(.failed(.unused))
        XCTAssertEqual(clock.set.count, 2, "none is set after the end")
    }

    func testTheyDoNotRunWhileTextsAreLookedForAndBeginAnewAfterwards() throws {
        let clock = Clock(), it = try Rig(tempDir(), clock: clock)
        defer { it.end() }
        try it.opened()
        try it.looksForTexts()
        clock.pass(20)
        clock.ring()
        // Its answer comes behind the alarm.
        XCTAssertEqual(try it.ask(2, .texts(number: 1, from: 0, count: 1)), .refused(.textsGone), "it goes on")
        XCTAssertEqual(clock.set, [10], "no alarm stands while a person waits")
        clock.pass(20)
        it.stop.letGo()
        XCTAssertEqual(try it.next(), .news(.textsFound(MemoryTextsFound(number: 1, count: 1, end: .done))))
        XCTAssertEqual(clock.set, [10, 10])
        clock.pass(10)
        clock.ring()
        try it.assertOver(.failed(.unused))
    }

    /// The question of the tool, then the one of macOS.
    func testAQuestionThatStandsGoesAfterTenMinutes() throws {
        for isMacOS in [false, true] {
            let clock = Clock(), asker = LabToolRig.Asker(isMacOS ? .read : nil), gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            var system = LabToolRig.system { _ in
                gate.wait()
                return (KERN_FAILURE, 0)
            }
            clock.put(into: &system)
            let rig = try LabToolRig(system, asker: asker, folder: tempDir())
            try rig.open(reach: .onlyReading)
            XCTAssertTrue(rig.waitFor { isMacOS ? rig.ports.value == 1 : asker.asked.value.count == 1 })
            XCTAssertEqual(clock.set, [10])
            clock.pass(10)
            clock.ring()
            // Behind the alarm: a question that stays ends with another word, not with a minute of waiting. Nobody may be there to take it.
            let stop = LabWire.frame(.stop)
            _ = Darwin.send(rig.prosper, stop, stop.count, 0)
            XCTAssertEqual(try rig.next(), .failed(.unused))
            XCTAssertEqual(rig.ended(), .done)
            XCTAssertEqual([asker.withdrawn.value, rig.ports.value], [1, isMacOS ? 1 : 0], "the question is gone")
        }
    }

    /// After waking the pipe may be heard before the alarm.
    func testCallsAfterSleepOverTheEndGetTheEndAndNoAnswer() throws {
        let clock = Clock(), it = try Rig(tempDir(), clock: clock)
        defer { it.end() }
        try it.opened()
        clock.pass(8 * 60)
        it.rig.say(raw: LabWire.frame(.call(1, .regions(.usual, from: 0))) + LabWire.frame(.call(2, .textsStop(keeps: true))))
        try it.assertOver(.failed(.unused))
        clock.ring()   // late: nothing comes of it
        XCTAssertTrue(try it.next() == nil, "one last word, and nothing behind it")
    }

    /// What was under way when they ended does not go on: no question after the look at the program, no opening after the port.
    func testWhatWasUnderWayInSleepDoesNotGoOn() throws {
        let clock = Clock(), asker = LabToolRig.Asker(.read)
        var system = LabToolRig.system()
        clock.put(into: &system)
        system.judge = { _, _ in
            clock.pass(10)
            return .ask(maker: nil, lines: [], ownBuildBox: false)
        }
        let rig = try LabToolRig(system, asker: asker, folder: tempDir())
        try rig.open(reach: .onlyReading)
        XCTAssertEqual(try rig.next(), .failed(.unused))
        XCTAssertEqual(rig.ended(), .done)
        XCTAssertEqual([asker.asked.value.count, rig.ports.value], [0, 0])

        let other = Clock()
        other.whileMacOSAsks.value = 10
        let it = try Rig(tempDir(), clock: other)
        defer { it.end() }
        try it.assertOver(.failed(.unused))   // and the port is back
    }

    func testTheLabHasNoSuchLimit() throws {
        let clock = Clock(), it = try Rig(tempDir(), reach: .lab, clock: clock)
        defer { it.end() }
        guard case .opened? = try it.next() else { return XCTFail("not opened") }
        for number in [UInt32(1), 2, 3] {
            clock.pass(24 * 60)
            XCTAssertEqual(try it.ask(number, .textsStop(keeps: true)), .heard)
        }
        XCTAssertEqual([clock.looks.value, clock.alarms.value.count], [0, 0], "no look at the clock, no alarm")
    }

    func testWithoutAnAlarmNothingIsAskedOrOpened() throws {
        let asker = LabToolRig.Asker(.read)
        var system = LabToolRig.system()
        system.alarm = { _, _, _ in nil }
        let rig = try LabToolRig(system, asker: asker, folder: tempDir())
        try rig.open(reach: .onlyReading)
        XCTAssertEqual(rig.ended(), .broken)
        XCTAssertEqual([asker.asked.value.count, rig.ports.value], [0, 0])
    }

    /// The kernel's own timer: once, not early, and not at all when it was dropped.
    func testTheRealAlarmRingsOnceAndNotWhenDropped() throws {
        let clock = LabSystem().clock, queue = DispatchQueue(label: "alarm-row"), rung = Shared<[String]>([]), at = Shared<UInt64>(0)
        func wait(for count: Int) -> Bool {
            let end = Date(timeIntervalSinceNow: 60)
            while rung.value.count < count, Date() < end { usleep(1000) }
            return rung.value.count >= count
        }
        // Dropped on its own queue, so that a stall cannot let it ring before that.
        queue.sync { XCTAssertFalse(LabAlarm.system(20_000_000, queue) { rung.change { $0.append("dropped") } } == nil) }
        let start = clock()
        let first = LabAlarm.system(30_000_000, queue) {
            at.value = clock()
            rung.change { $0.append("first") }
        }
        XCTAssertTrue(wait(for: 1))
        XCTAssertGreaterThanOrEqual(at.value, start + 30_000_000)
        let second = LabAlarm.system(30_000_000, queue) { rung.change { $0.append("second") } }
        XCTAssertTrue(wait(for: 2))
        XCTAssertEqual(rung.value, ["first", "second"])
        withExtendedLifetime((first, second)) {}
    }

    // MARK: no core file (#3560)

    /// With the words of a release and with those of a test. The real limit is never set here: it would be this program's own.
    func testTheCoreLimitComesBeforeThePort() throws {
        for words in [[], [LabRealTool.word, "yes", "/tmp"]] {
            for reach in LabReach.allCases {
                let order = Shared<[String]>([])
                let program = LabProgram.from(words, noCoreFile: {
                    order.change { $0.append("limit") }
                    return true
                }, person: nil)
                XCTAssertFalse(program == nil)
                let rig = try LabToolRig(LabToolRig.system { _ in
                    order.change { $0.append("port") }
                    return (KERN_FAILURE, 0)
                }, asker: LabToolRig.Asker(.read), folder: tempDir())
                try rig.open(reach: reach)
                XCTAssertEqual(rig.ended(), .done)
                XCTAssertEqual(order.value, ["limit", "port"])
            }
            XCTAssertTrue(LabProgram.from(words, noCoreFile: { false }, person: nil) == nil, "without it there is no program to start")
        }
        for answer in [Int32(0), -1] {
            var seen: [[UInt64]] = []
            let isSet = LabProgram.limitCore { which, limit in
                seen.append([UInt64(which), limit.rlim_cur, limit.rlim_max])
                return answer
            }
            XCTAssertEqual(isSet, answer == 0)
            XCTAssertEqual(seen, [[UInt64(RLIMIT_CORE), 0, 0]], "soft and hard")
        }
    }

    // MARK: the wire

    func testWhatItMayDoGoesOverTheWireAndAnythingElseIsTheEnd() throws {
        func read(_ bytes: [UInt8]) throws(StageDecoder.Problem) -> LabMessage? {
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(bytes)
            return try decoder.next()
        }
        func problem(_ bytes: [UInt8]) -> StageDecoder.Problem? { do throws(StageDecoder.Problem) { _ = try read(bytes); return nil } catch { return error } }
        // 4 for the length, version, message; then pid, unique number, version of the program, session.
        let place = 4 + 2 + 4 + 8 + 4 + 1
        XCTAssertEqual(LabWire.version, 21)
        for reach in LabReach.allCases {
            let open = LabMessage.open(LabOpen(target: LabToolRig.target, asker: "Prosper", session: .none, reach: reach)), frame = LabWire.frame(open)
            XCTAssertEqual(try read(frame), open)
            guard frame.count > place else { return XCTFail("too short") }
            XCTAssertEqual(frame[place], reach.rawValue)
            var bad: [(String, [UInt8], StageDecoder.Problem)] = ([0, 3, .max] as [UInt8]).map { value in
                var other = frame
                other[place] = value
                return ("\(value)", other, .payload)
            }
            var older = frame
            older[4] = 9
            var without = frame   // as version 9 had it, but with today's number
            without.remove(at: place)
            without[3] -= 1
            bad += [("an older version", older, .version), ("without it", without, .payload)]
            for (what, bytes, want) in bad {
                XCTAssertEqual(problem(bytes), want, what)
                let asker = LabToolRig.Asker(.read), rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
                XCTAssertEqual(try rig.next(), .ask)
                rig.say(raw: bytes)
                XCTAssertEqual(rig.ended(), .broken, what)
                XCTAssertEqual([asker.asked.value.count, rig.ports.value], [0, 0], what)
            }
        }
    }

    func testTheDoorHandsOverWhatItWasTold() throws {
        for reach in LabReach.allCases {
            let tool = MemoryToolStart.make(pid: 1, .init(unique: 1, version: 1), path: "/nowhere/Made Up", asker: "", session: .none, reach: reach, program: "/nowhere/tool",
                                            pair: { nil }, { _ in }, gone: {})
            let open = Mirror(reflecting: tool).children.first { $0.label == "open" }?.value as? LabOpen
            XCTAssertEqual(open?.reach, reach)
        }
    }
}
