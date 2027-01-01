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

        init(_ folder: URL, reach: LabReach = .onlyReading, says answer: LabToolRig.Asker.Answer = .read) throws {
            let practice = try PracticeRig(), ends = ends, writers = writers, memory = memory, stop = stop, holds = holds
            (self.practice, asker) = (practice, LabToolRig.Asker(answer))
            var facts = LabToolRig.facts
            (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
            let now = facts, port = try practice.readPort()
            (self.port, rights) = (port, PracticeRig.rights(port))
            target = LabTarget(pid: now.pid, unique: now.unique, version: now.version, path: LabToolRig.target.path)
            for (offset, byte) in "Hello one".utf8.enumerated() { memory.put(byte, at: 0x10010 + UInt64(offset)) }
            memory.onRead = { _ in if holds.change({ defer { $0 = false }; return $0 }) { stop.hold() } }
            var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
            system.look = { _ in now }
            system.watch = { _, end in ends.value = end; return LabWatch(nil) }
            // A hand that was made all the same could change the program, so that the row sees it.
            system.controlPort = { _ in (KERN_SUCCESS, practice.controlPort()) }
            system.writer = { port, target throws(TargetRefusal) in
                writers.change { $0 += 1 }
                return try MachWriter(port: port, expecting: target)
            }
            system.textSource = { _ in
                MemoryTextsJob.Source(memory: memory, map: { _ throws(ReadFault) in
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
            XCTAssertEqual(try next(), last, file: file, line: line)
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

    // MARK: the calls

    /// Every call there is. Two switches without a default: a new call compiles here only with a kind of its own, and each kind is sent.
    private enum Kind: CaseIterable {
        case regions, readMany, scanStart, scanNext, scanUndo, forget, results, askToChange, takeBack, change, hold, letGo, modulesStamp, modules, pause, goOn
        case mapStart, pathsStart, pathsAnswer, paths, textsStart, texts, textsStop
        init(_ call: LabCall) {
            self = switch call {
            case .regions: .regions
            case .readMany: .readMany
            case .scanStart: .scanStart
            case .scanNext: .scanNext
            case .scanUndo: .scanUndo
            case .forget: .forget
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
            }
        }
        /// Each one that would be done with a yes for changing: `place` has 111,111.
        func call(_ place: UInt64) -> LabCall {
            let rule = LabRule(.exact, .int32, first: "111111", locale: "en_US"), new = littleEndian(Int32(5))
            return switch self {
            case .regions: .regions(.usual, from: 0)
            case .readMany: .readMany([LabPiece(address: place, count: 4)])
            case .scanStart: .scanStart(rule, step: 0, .usual)
            case .scanNext: .scanNext(rule)
            case .scanUndo: .scanUndo
            case .forget: .forget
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
            }
        }
    }

    func testOfAllCallsExactlyFiveAreAnswered() throws {
        let it = try Rig(tempDir())
        defer { it.end() }
        try it.opened()
        let place = try it.practice.address("i32")
        var answered: [Kind] = []
        for (at, kind) in Kind.allCases.enumerated() {
            let call = kind.call(place)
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
        XCTAssertEqual(try it.ask(1, Kind.change.call(try it.practice.address("i32"))), .changed([.written(old: littleEndian(Int32(111_111)))]))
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
        it.rig.say(.cancel)
        // Its answer comes behind the cancel, so that is heard before the read goes on.
        XCTAssertEqual(try it.ask(2, .texts(number: 1, from: 0, count: 1)), .refused(.textsGone), "nothing is found yet")
        it.stop.letGo()
        guard case .news(.textsFound(let found))? = try it.next() else { return XCTFail("no end of the look") }
        XCTAssertEqual(found.end, .cancelled)
        XCTAssertEqual(try it.ask(3, .textsStop(keeps: false)), .heard)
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
        XCTAssertEqual(LabWire.version, 10)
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
