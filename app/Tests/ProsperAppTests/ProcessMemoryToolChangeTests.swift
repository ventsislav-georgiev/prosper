import Darwin
import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3411: the tool's server with the practice program and its own ports. Counts at the seams what is asked of macOS and
/// each look and write of the hand.
final class ChangeRig: @unchecked Sendable {
    /// Answers the first question at once, the others when the test says so.
    final class Asker: LabAsking {
        let first: LabYes.Right
        let asked = Shared<[(question: LabQuestion, answer: @Sendable (LabAnswer) -> Void)]>([]), withdrawn = Shared(0)
        init(_ first: LabYes.Right) { self.first = first }
        func withdraw() { withdrawn.change { $0 += 1 } }
        func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void) {
            let count = asked.change { $0.append((question, answer)); return $0.count }
            if count == 1 { answer(.yes(LabYes(question.about, first))) }
        }
    }

    /// What went through the writers.
    final class Seam: Sendable {
        let made = Shared(0), dropped = Shared(0), writes = Shared(0), looks = Shared(0), putBack = Shared(0)
        /// Before each write, and as a writer is made.
        let before = Shared<@Sendable () -> Void>({}), making = Shared<@Sendable () -> Void>({})
        /// Before each look at a held value.
        let keeping = Shared<@Sendable () -> Void>({})
        var all: Int { writes.value + looks.value }
    }
    private final class Writer: LabWriting {
        let real: MachWriter, seam: Seam
        init(_ real: MachWriter, _ seam: Seam) {
            (self.real, self.seam) = (real, seam)
            seam.made.change { $0 += 1 }
            seam.making.value()
        }
        deinit { seam.dropped.change { $0 += 1 } }
        func write(_ bytes: [UInt8], at address: UInt64, expecting old: [UInt8]?) -> WriteAnswer {
            seam.writes.change { $0 += 1 }
            seam.before.value()
            return real.write(bytes, at: address, expecting: old)
        }
        func keep(at address: UInt64, count: Int, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer? {
            seam.looks.change { $0 += 1 }
            seam.keeping.value()
            let answer = real.keep(at: address, count: count, wanted)
            if case .written = answer { seam.putBack.change { $0 += 1 } }
            return answer
        }
        func pause() -> PauseAnswer { real.pause() }
    }

    let practice: PracticeRig, rig: LabToolRig, asker: Asker, seam = Seam(), target: LabTarget
    let facts: Shared<LabFacts>, ends = Shared<(@Sendable () -> Void)?>(nil)
    let hand: LabHand
    /// Of this test to the practice program's port, before the tool asked for it.
    let rights: Int
    private(set) var news: [LabNews] = [], order: [UInt32] = []
    private var replies: [UInt32: LabReply] = [:], number: UInt32 = 0

    /// `control`: what macOS answers; nil: the practice program's own port.
    init(_ right: LabYes.Right = .change, folder: URL, path: String = LabToolRig.target.path, control: (@Sendable (PracticeRig) -> (kern_return_t, mach_port_t))? = nil,
         limits: @escaping (inout LabServerLimits) -> Void = { _ in }) throws {
        let practice = try PracticeRig(), asker = Asker(right), seam = seam, ends = ends
        (self.practice, self.asker) = (practice, asker)
        var made = LabToolRig.facts
        (made.pid, made.version, made.path) = (practice.identity.pid, practice.identity.version, path)
        let facts = Shared(made)
        self.facts = facts
        target = LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: path)
        let read = try practice.readPort()
        var system = LabToolRig.system { _ in (KERN_SUCCESS, read) }
        system.look = { _ in facts.value }
        system.watch = { _, end in ends.value = end; return LabWatch(nil) }
        system.controlPort = { yes in
            XCTAssertEqual(yes.right, .change)
            return control?(practice) ?? (KERN_SUCCESS, practice.controlPort())
        }
        system.writer = { port, target throws(TargetRefusal) in Writer(try MachWriter(port: port, expecting: target), seam) }
        rights = PracticeRig.rights(practice.task)
        rig = try LabToolRig(system, asker: asker, folder: folder, limits: { $0.hold = 0.01; $0.leave = 60; limits(&$0) })
        try rig.open(target, reach: .lab)
        guard case .opened = try rig.next(), let hand = rig.server.hand else { throw MemoryPracticeTests.Trouble(description: "not opened") }
        self.hand = hand
        if right == .change { XCTAssertEqual(try rig.next(), .news(.mayChange(.yes))) }
    }

    @discardableResult
    func say(_ call: LabCall) -> UInt32 {
        number += 1
        rig.say(.call(number, call))
        return number
    }
    /// The answer to this call; what comes before it is kept. nil: another word came, or the end.
    func reply(_ number: UInt32) throws -> LabReply? {
        while replies[number] == nil {
            guard try hear() else { return nil }
        }
        return replies[number]
    }
    func ask(_ call: LabCall) throws -> LabReply? { try reply(say(call)) }
    /// The next news but how far a search is.
    func nextNews() throws -> LabNews? {
        let before = news.count
        while news.count == before { guard try hear() else { return nil } }
        return news.last
    }
    private func hear() throws -> Bool {
        switch try rig.next() {
        case .reply(let number, let reply):
            order.append(number)
            replies[number] = reply
        case .news(.progress): break
        case .news(let one): news.append(one)
        case let other:
            XCTFail("\(String(describing: other))")
            return false
        }
        return true
    }

    func change(_ address: UInt64, _ new: Int32, over old: Int32) -> LabCall { .change([MemoryChange(address: address, new: littleEndian(new), expected: littleEndian(old))]) }
    func say(_ name: String) throws -> String { String(try practice.child.ask("say \(name)").split(separator: " ").last ?? "") }
    /// Asked until it is so.
    func until(_ name: String, _ want: String) throws -> Bool {
        let end = Date(timeIntervalSinceNow: 60)
        while Date() < end {
            if try say(name) == want { return true }
            usleep(2000)
        }
        return false
    }
    /// Some whole turns of the held rows went by.
    func turns(_ count: Int = 3, rows: Int = 1) -> Bool {
        let from = seam.looks.value
        return rig.waitFor { self.seam.looks.value >= from + (count + 1) * rows }
    }
    /// The port is back, and nothing writes any more.
    func assertOver(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rig.ended(), .done, what, file: file, line: line)
        let count = seam.all
        XCTAssertTrue(rig.waitFor { self.seam.dropped.value == self.seam.made.value && PracticeRig.rights(self.practice.task) == self.rights }, "the port is back: \(what)", file: file, line: line)
        usleep(100_000)
        XCTAssertEqual(seam.all, count, "no write after the end: \(what)", file: file, line: line)
    }
    func end() { rig.close(); practice.end() }
}

final class ProcessMemoryToolChangeTests: XCTestCase {
    // MARK: the right and the port

    func testWithAYesForReadingNothingIsChangedAndNoPortIsAskedFor() throws {
        let it = try ChangeRig(.read, folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .refused(.onlyReading))
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), .refused(.onlyReading))
        XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]))
        XCTAssertEqual([it.rig.ports.value, it.rig.controls.value, it.seam.made.value], [1, 0, 0])
    }

    /// Without the right in it the function does not get as far as to ask macOS.
    func testTheCallForThePortNeedsTheRight() {
        let (answer, port) = LabPort.control(LabYes(LabAbout(target: LabToolRig.target, session: .none), .read))
        XCTAssertEqual([answer, kern_return_t(port)], [KERN_NO_ACCESS, 0])
    }

    func testTheFirstChangeAsksForThePortAndEachGetsItsAnswer() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32"), page = UInt64(getpagesize()), base = try it.practice.made("region 9")
        XCTAssertEqual(it.rig.controls.value, 0, "not with the yes")
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .changed([.written(old: littleEndian(Int32(111_111)))]))
        XCTAssertEqual(try it.say("i32"), "5")
        XCTAssertEqual(try it.ask(it.change(place, 111_111, over: 5)), .changed([.written(old: littleEndian(Int32(5)))]), "taken back")
        XCTAssertEqual(it.rig.controls.value, 1)

        // A long one over many pages, then one that ends on a page that is not writable, and all the other answers in one list.
        let count = MemoryChange.longest, long = base + 100
        guard case .pieces(let pieces)? = try it.ask(.readMany([LabPiece(address: long, count: UInt32(count))])), let lies = pieces.first ?? nil else { return XCTFail("no bytes") }
        let new = [UInt8](repeating: 7, count: count)
        XCTAssertEqual(try it.ask(.change([MemoryChange(address: long, new: new, expected: lies)])), .changed([.written(old: lies)]))
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: long, count: UInt32(count))])), .pieces([new]))
        let locked = try it.practice.child.ask("lock 8"), edge = base + 8 * page - 4
        guard case .pieces(let near)? = try it.ask(.readMany([LabPiece(address: edge, count: 8)])), let around = near.first ?? nil else { return XCTFail("no bytes") }
        let list = [MemoryChange(address: place, new: littleEndian(Int32(6)), expected: littleEndian(Int32(4))), MemoryChange(address: edge, new: [UInt8](repeating: 1, count: 8), expected: around),
                    MemoryChange(address: 8, new: [1], expected: [1]), MemoryChange(address: .max, new: [1, 2], expected: [1, 2]),
                    MemoryChange(address: place, new: littleEndian(Int32(7)), expected: littleEndian(Int32(111_111)))]
        XCTAssertEqual(try it.ask(.change(list)), .changed([.otherBytes(littleEndian(Int32(111_111))), .notWritable(.protected), .notWritable(.nothingThere), .notWritable(.nothingThere),
                                                           .written(old: littleEndian(Int32(111_111)))]))
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: edge, count: 8)])), .pieces([around]), "whole or not at all")
        XCTAssertEqual(try it.practice.child.ask("page 8"), locked, "its protection stays")
        XCTAssertEqual(try it.say("i32"), "7")
        XCTAssertEqual([it.rig.controls.value, it.seam.made.value], [1, 1])
    }

    func testANoOfMacOSIsForThisChangeAndTheNextAsksAnew() throws {
        let asked = Shared(0)
        let it = try ChangeRig(folder: tempDir()) { practice in asked.change { $0 += 1; return $0 } == 1 ? (KERN_FAILURE, 0) : (KERN_SUCCESS, practice.controlPort()) }
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .refused(.changeNotAllowed))
        XCTAssertEqual(try it.say("i32"), "111111")
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]), "reading goes on")
        XCTAssertEqual(it.rig.controls.value, 1, "not before the next change")
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), .holding(1))
        XCTAssertEqual(it.rig.controls.value, 2)
        XCTAssertTrue(try it.until("i32", "5"))
    }

    func testThePortOfAnotherProgramEndsItAndIsGivenBack() throws {
        let other = try PracticeRig()
        defer { other.end() }
        let before = PracticeRig.rights(other.task)
        let it = try ChangeRig(folder: tempDir()) { _ in (KERN_SUCCESS, other.controlPort()) }
        defer { it.end() }
        it.say(it.change(try it.practice.address("i32"), 5, over: 111_111))
        XCTAssertEqual(try it.rig.next(), .failed(.anotherProgram))
        XCTAssertEqual(PracticeRig.rights(other.task), before)
        it.assertOver("another program")
        XCTAssertEqual(it.seam.all, 0)
    }

    /// macOS asks the person: reads are answered meanwhile, two changes wait for one question and are answered in their order.
    func testTwoChangesAtOnceWaitForOneQuestionOfMacOS() throws {
        for isGiven in [true, false] {
            let wait = DispatchSemaphore(value: 0)
            let it = try ChangeRig(folder: tempDir()) { practice in
                wait.wait()
                return isGiven ? (KERN_SUCCESS, practice.controlPort()) : (KERN_FAILURE, 0)
            }
            defer { it.end() }
            let place = try it.practice.address("i32")
            let first = it.say(it.change(place, 5, over: 111_111)), second = it.say(it.change(place, 6, over: 5)), read = it.say(.readMany([LabPiece(address: place, count: 4)]))
            XCTAssertEqual(try it.reply(read), .pieces([littleEndian(Int32(111_111))]))
            XCTAssertEqual(it.order, [read])
            wait.signal()
            XCTAssertEqual(try it.reply(second), isGiven ? .changed([.written(old: littleEndian(Int32(5)))]) : .refused(.changeNotAllowed))
            XCTAssertEqual(it.order, [read, first, second])
            XCTAssertEqual(it.rig.controls.value, 1)
            XCTAssertEqual(try it.say("i32"), isGiven ? "6" : "111111")
        }
    }

    func testThePortGoesBackWhenNothingNeedsIt() throws {
        XCTAssertEqual(LabServerLimits().idle, 60)
        let it = try ChangeRig(folder: tempDir(), limits: { $0.idle = 0.05 })
        defer { it.end() }
        let place = try it.practice.address("i32")
        _ = try it.ask(it.change(place, 5, over: 111_111))
        XCTAssertTrue(it.rig.waitFor { it.seam.dropped.value == 1 })
        XCTAssertTrue(it.rig.waitFor { PracticeRig.rights(it.practice.task) == it.rights })
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), .holding(1))
        XCTAssertEqual(it.rig.controls.value, 2, "asked anew")
        XCTAssertTrue(it.turns(20))
        XCTAssertEqual(it.seam.dropped.value, 1, "a held row needs it")
        XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
        XCTAssertTrue(it.rig.waitFor { it.seam.dropped.value == 2 })
        let looks = it.seam.looks.value
        usleep(100_000)
        XCTAssertEqual(it.seam.looks.value, looks, "no timer without a row")
    }

    // MARK: asking later

    func testTheQuestionIsPutAgainWithTheWishToChange() throws {
        let it = try ChangeRig(.read, folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32"), about = LabAbout(target: it.target, session: .none)
        XCTAssertEqual(try it.ask(.takeBack), .refused(.noQuestion))
        func ask(_ count: Int) throws {
            XCTAssertEqual(try it.ask(.askToChange), .asking)
            XCTAssertTrue(it.rig.waitFor { it.asker.asked.value.count == count })
        }
        func say(_ answer: LabAnswer, to number: Int) { it.asker.asked.value.dropFirst(number - 1).first?.answer(answer) }
        try ask(2)
        var first = try XCTUnwrap(it.asker.asked.value.first?.question)
        XCTAssertEqual(first.wish, .read)
        first.wish = .change
        XCTAssertEqual(it.asker.asked.value.last?.question, first, "the same target, only the wish is another")
        XCTAssertEqual(try it.ask(.askToChange), .refused(.alreadyAsking))
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]), "reading goes on")
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .refused(.onlyReading))

        XCTAssertEqual(try it.ask(.takeBack), .takenBack)
        XCTAssertEqual(try it.nextNews(), .mayChange(.takenBack))
        XCTAssertEqual(it.asker.withdrawn.value, 1)
        // The late yes to the question that was taken back is none to the one that stands now.
        try ask(3)
        say(.yes(LabYes(about, .change)), to: 2)
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .refused(.onlyReading))
        let old = LabTarget(pid: it.target.pid, unique: it.target.unique, version: it.target.version &+ 1, path: it.target.path)
        for (at, answer) in [LabAnswer.no, .yes(LabYes(about, .read)), .yes(LabYes(LabAbout(target: old, session: .none), .change))].enumerated() {
            if at > 0 { try ask(3 + at) }
            say(answer, to: 3 + at)
            XCTAssertEqual(try it.nextNews(), .mayChange(.no), "\(at)")
            XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .refused(.onlyReading), "\(at)")
        }
        try ask(6)
        say(.yes(LabYes(about, .change)), to: 6)
        XCTAssertEqual(try it.nextNews(), .mayChange(.yes))
        XCTAssertEqual(try it.ask(.askToChange), .refused(.mayChangeAlready))
        XCTAssertEqual(it.rig.controls.value, 0, "the yes asks macOS for nothing")
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .changed([.written(old: littleEndian(Int32(111_111)))]))
        XCTAssertEqual([it.rig.controls.value, it.rig.ports.value], [1, 1])
    }

    /// #3418: Stop Changing. What was held is let go, the program is still read, and only a new yes allows changing again.
    func testTheYesIsTakenBackAndTheRowsWithIt() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32"), hold = LabCall.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])
        XCTAssertEqual(try it.ask(hold), .holding(1))
        XCTAssertTrue(try it.until("i32", "5"))
        XCTAssertEqual(try it.ask(.takeBack), .takenBack)
        XCTAssertEqual(try it.nextNews(), .mayChange(.takenBack))
        XCTAssertEqual(it.asker.withdrawn.value, 0, "no question stood")
        XCTAssertEqual(it.seam.dropped.value, 1, "the port is back with the answer")
        XCTAssertEqual(PracticeRig.rights(it.practice.task), it.rights)
        XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
        let count = it.seam.all
        XCTAssertEqual(try it.ask(it.change(place, 6, over: 5)), .refused(.onlyReading))
        XCTAssertEqual(try it.ask(hold), .refused(.onlyReading))
        XCTAssertEqual(try it.ask(.takeBack), .refused(.noQuestion))
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(5))]), "reading goes on")
        XCTAssertEqual(it.seam.all, count, "nothing looks or writes any more")

        XCTAssertEqual(try it.ask(.askToChange), .asking)
        XCTAssertTrue(it.rig.waitFor { it.asker.asked.value.count == 2 })
        it.asker.asked.value.last?.answer(.yes(LabYes(LabAbout(target: it.target, session: .none), .change)))
        XCTAssertEqual(try it.nextNews(), .mayChange(.yes))
        XCTAssertEqual(try it.ask(it.change(place, 6, over: 5)), .changed([.written(old: littleEndian(Int32(5)))]))
        XCTAssertEqual(it.rig.controls.value, 2, "a new question to macOS")
        XCTAssertTrue(it.rig.waitFor { it.seam.all == count + 1 }, "the row of before is not held again")
    }

    /// Asks the person anew, who says yes.
    private func allowAnew(_ it: ChangeRig) throws {
        let count = it.asker.asked.value.count
        XCTAssertEqual(try it.ask(.askToChange), .asking)
        XCTAssertTrue(it.rig.waitFor { it.asker.asked.value.count == count + 1 })
        it.asker.asked.value.last?.answer(.yes(LabYes(LabAbout(target: it.target, session: .none), .change)))
        XCTAssertEqual(try it.nextNews(), .mayChange(.yes))
    }

    /// The person says yes to macOS after Stop Changing, or no: nothing that waited is written or held, each has one answer.
    func testStopWhileMacOSAsksAnswersAllThatWaitedAndGivesTheLatePortBack() throws {
        for isGiven in [true, false] {
            let wait = DispatchSemaphore(value: 0), given = Shared(0)
            let it = try ChangeRig(folder: tempDir()) { practice in
                wait.wait()
                defer { given.change { $0 += 1 } }
                return isGiven ? (KERN_SUCCESS, practice.controlPort()) : (KERN_FAILURE, 0)
            }
            defer { it.end() }
            let place = try it.practice.address("i32")
            let calls = [it.say(it.change(place, 5, over: 111_111)), it.say(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), it.say(.letGo([1]))]
            XCTAssertTrue(it.rig.waitFor { it.rig.controls.value == 1 })
            let stop = it.say(.takeBack)
            XCTAssertEqual(try it.reply(stop), .takenBack, "it does not wait for macOS")
            XCTAssertEqual(it.order, calls + [stop])
            XCTAssertEqual(try calls.map { try it.reply($0) }, [.refused(.onlyReading), .refused(.onlyReading), .holding(0)])
            XCTAssertEqual(try it.nextNews(), .mayChange(.takenBack))
            wait.signal()
            XCTAssertTrue(it.rig.waitFor { given.value == 1 })
            // `rights` may be read before the port has come: the hand is behind it once this has its answer.
            XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
            XCTAssertTrue(it.rig.waitFor { PracticeRig.rights(it.practice.task) == it.rights })
            XCTAssertEqual(it.order.count, calls.count + 2, "no answer twice")
            XCTAssertEqual([it.seam.made.value, it.seam.all, it.rig.controls.value], [0, 0, 1])
            XCTAssertEqual(try it.say("i32"), "111111")
            XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]), "reading goes on")
        }
    }

    /// The old question of macOS still stands: what comes with the new yes waits behind it and gets a port of its own, also when the
    /// old question is answered with a no. macOS never asks two things at once.
    func testANewYesWhileMacOSStillAsksForTheOldOneAsksAnewBehindIt() throws {
        for isGiven in [true, false] {
            let first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0), asked = Shared(0)
            let it = try ChangeRig(folder: tempDir()) { practice in
                let isFirst = asked.change { $0 += 1; return $0 } == 1
                (isFirst ? first : second).wait()
                return isGiven || !isFirst ? (KERN_SUCCESS, practice.controlPort()) : (KERN_FAILURE, 0)
            }
            defer { it.end() }
            let place = try it.practice.address("i32"), old = it.say(it.change(place, 5, over: 111_111))
            XCTAssertTrue(it.rig.waitFor { asked.value == 1 })
            XCTAssertEqual(try it.ask(.takeBack), .takenBack)
            XCTAssertEqual(try it.nextNews(), .mayChange(.takenBack))
            try allowAnew(it)
            let new = it.say(it.change(place, 6, over: 111_111))
            XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]))
            XCTAssertEqual(asked.value, 1, "one question of macOS at a time")
            first.signal()
            XCTAssertTrue(it.rig.waitFor { asked.value == 2 })
            XCTAssertEqual([it.seam.made.value, it.seam.all], [0, 0], "the old port changes nothing")
            XCTAssertTrue(it.rig.waitFor { PracticeRig.rights(it.practice.task) == it.rights }, "and is back")
            second.signal()
            XCTAssertEqual(try it.reply(new), .changed([.written(old: littleEndian(Int32(111_111)))]))
            XCTAssertEqual(try it.reply(old), .refused(.onlyReading))
            XCTAssertEqual(try it.say("i32"), "6")
            XCTAssertEqual([it.rig.controls.value, it.seam.made.value, it.seam.writes.value], [2, 1, 1])
        }
    }

    /// The write under way is finished, the rest of its list and the row behind it are not begun, and Stop Changing is answered after that.
    /// A question for a new yes comes only then.
    func testStopBetweenTwoChangesWritesNoOther() throws {
        let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
        defer { it.end() }
        let place = try it.practice.address("i32"), other = try it.practice.address("i64"), before = littleEndian(Int64(1_111_111_111_111))
        it.seam.before.value = { wait.wait() }
        let list = it.say(.change([MemoryChange(address: place, new: littleEndian(Int32(5)), expected: littleEndian(Int32(111_111)))]
                + [Int64(7), 8].map { MemoryChange(address: other, new: littleEndian($0), expected: before) }))
        let hold = it.say(.hold([MemoryHold(id: 1, address: other, bytes: littleEndian(Int64(9)))]))
        XCTAssertTrue(it.rig.waitFor { it.seam.writes.value == 1 })
        let stop = it.say(.takeBack), ask = it.say(.askToChange)
        XCTAssertEqual(try it.reply(ask), .asking)
        XCTAssertEqual(it.order, [ask], "Stop Changing waits for the write")
        XCTAssertEqual(it.asker.asked.value.count, 1, "nobody is asked before that")
        for _ in 0..<3 { wait.signal() }
        XCTAssertEqual(try it.reply(stop), .takenBack)
        XCTAssertEqual(it.order, [ask, list, hold, stop])
        XCTAssertEqual(try it.reply(list), .changed([.written(old: littleEndian(Int32(111_111))), .notWritable(.stopped), .notWritable(.stopped)]))
        XCTAssertEqual(try it.reply(hold), .refused(.onlyReading))
        XCTAssertEqual(try it.nextNews(), .mayChange(.takenBack))
        XCTAssertEqual([it.seam.writes.value, it.seam.looks.value, it.seam.dropped.value], [1, 0, 1])
        XCTAssertEqual([try it.say("i32"), try it.say("i64")], ["5", "1111111111111"])
        XCTAssertTrue(it.rig.waitFor { it.asker.asked.value.count == 2 })
        it.asker.asked.value.last?.answer(.yes(LabYes(LabAbout(target: it.target, session: .none), .change)))
        XCTAssertEqual(try it.nextNews(), .mayChange(.yes))
        XCTAssertEqual(try it.ask(.change([MemoryChange(address: other, new: littleEndian(Int64(7)), expected: before)])), .changed([.written(old: before)]))
    }

    /// The question that was asked for in between is taken back too, before anybody saw it.
    func testAQuestionTakenBackBeforeTheStopIsDoneIsNeverPut() throws {
        let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
        defer { it.end() }
        it.seam.before.value = { wait.wait() }
        it.say(it.change(try it.practice.address("i32"), 5, over: 111_111))
        XCTAssertTrue(it.rig.waitFor { it.seam.writes.value == 1 })
        let stop = it.say(.takeBack)
        XCTAssertEqual(try it.ask(.askToChange), .asking)
        let back = it.say(.takeBack), late = it.say(.takeBack)
        XCTAssertEqual(try it.reply(late), .refused(.noQuestion))
        XCTAssertFalse(it.order.contains(back) || it.order.contains(stop), "the write still runs")
        wait.signal()
        XCTAssertEqual(try it.reply(stop), .takenBack)
        XCTAssertEqual(try it.reply(back), .takenBack)
        XCTAssertEqual(it.order.suffix(2), [stop, back])
        XCTAssertEqual(try it.ask(.takeBack), .refused(.noQuestion))
        XCTAssertEqual(it.asker.asked.value.count, 1)
    }

    /// #3425: the pass over the held values ends with the write under way.
    func testStopBetweenTwoHeldValuesWritesNoOther() throws {
        let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
        defer { it.end() }
        let place = try it.practice.address("i32"), other = try it.practice.address("i64")
        it.seam.keeping.value = { wait.wait() }
        it.say(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5))), MemoryHold(id: 2, address: other, bytes: littleEndian(Int64(9)))]))
        XCTAssertTrue(it.rig.waitFor { it.seam.looks.value == 1 })
        let stop = it.say(.takeBack)
        XCTAssertEqual(try it.ask(it.change(place, 6, over: 111_111)), .refused(.onlyReading), "the tool has read of the stop")
        for _ in 0..<3 { wait.signal() }
        XCTAssertEqual(try it.reply(stop), .takenBack)
        XCTAssertEqual([it.seam.looks.value, it.seam.putBack.value], [1, 1])
        XCTAssertEqual([try it.say("i32"), try it.say("i64")], ["5", "1111111111111"])
    }

    /// The yes of macOS and Stop Changing meet: the writer is just made.
    func testStopWhileTheWriterIsMadeHoldsNothing() throws {
        let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
        defer { it.end() }
        it.seam.making.value = { wait.wait() }
        let place = try it.practice.address("i32"), hold = it.say(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))]))
        XCTAssertTrue(it.rig.waitFor { it.seam.made.value == 1 })
        let stop = it.say(.takeBack)
        XCTAssertEqual(try it.ask(it.change(place, 6, over: 111_111)), .refused(.onlyReading), "the tool has read of the stop")
        wait.signal()
        XCTAssertEqual(try it.reply(stop), .takenBack)
        XCTAssertEqual(try it.reply(hold), .refused(.onlyReading))
        XCTAssertEqual([it.seam.all, it.seam.dropped.value], [0, 1])
        XCTAssertEqual(try it.say("i32"), "111111")
    }

    /// The end of all comes while Stop Changing waits for a write: one last word, and nothing after it.
    func testAnEndWhileStopWaitsForAWrite() throws {
        for how in End.allCases {
            let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
            defer { it.end() }
            it.seam.before.value = { wait.wait() }
            it.say(it.change(try it.practice.address("i32"), 5, over: 111_111))
            XCTAssertTrue(it.rig.waitFor { it.seam.writes.value == 1 })
            it.say(.takeBack)
            XCTAssertEqual(try it.ask(.askToChange), .asking)
            end(it, how)
            wait.signal()
            try assertLastWord(it, how)
            it.assertOver("\(how)")
            XCTAssertEqual(it.asker.asked.value.count, 1)
            XCTAssertEqual(it.seam.writes.value, 1)
        }
    }

    func testTheProgramIsLookedAtAgainAfterTheLaterYesAndItsEndTakesTheQuestionBack() throws {
        for isYes in [true, false] {
            let it = try ChangeRig(.read, folder: tempDir())
            defer { it.end() }
            XCTAssertEqual(try it.ask(.askToChange), .asking)
            XCTAssertTrue(it.rig.waitFor { it.asker.asked.value.count == 2 })
            if isYes {
                it.facts.change { $0.version &+= 1 }
                it.asker.asked.value.last?.answer(.yes(LabYes(LabAbout(target: it.target, session: .none), .change)))
            } else {
                it.ends.value?()
            }
            XCTAssertEqual(try it.rig.next(), .failed(isYes ? .anotherProgram : .targetEnded))
            XCTAssertEqual(it.asker.withdrawn.value, 1)
            it.assertOver("in the question")
            XCTAssertEqual(it.rig.controls.value, 0)
        }
    }

    // MARK: holding

    func testAHeldValueIsPutBackAndItsNumberTakesAnother() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.practice.child.ask("rise i32 1").hasPrefix("ok"), true)
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), .holding(1))
        XCTAssertTrue(it.rig.waitFor { it.seam.putBack.value > 5 }, "it rises, and is put back again and again")
        _ = try it.practice.child.ask("stop")
        XCTAssertTrue(try it.until("i32", "5"))
        XCTAssertTrue(it.turns())
        let count = it.seam.putBack.value
        XCTAssertTrue(it.turns())
        XCTAssertEqual(it.seam.putBack.value, count, "written only where the bytes differ")
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(8)))])), .holding(1))
        XCTAssertTrue(try it.until("i32", "8"))
        XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
        XCTAssertEqual(try it.practice.child.ask("set i32 9"), "ok i32 9")
        usleep(50_000)
        XCTAssertEqual(try it.say("i32"), "9", "let go")
    }

    func testANumberMayOnlyGrowOrOnlyFall() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32")
        for (way, there, kept, back) in [(MemoryHold.Way.onlyGrows(.int32), "-10", "50", "20"), (.onlyFalls(.int32), "10", "-50", "-20")] {
            _ = try it.practice.child.ask("set i32 \(there)")
            XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(try XCTUnwrap(Int32(there))), way: way)])), .holding(1))
            _ = try it.practice.child.ask("set i32 \(kept)")
            XCTAssertTrue(it.turns())
            XCTAssertEqual(try it.say("i32"), kept)
            _ = try it.practice.child.ask("set i32 \(back)")
            XCTAssertTrue(try it.until("i32", kept), "back to where it had come")
            XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
        }
        // One that counts up by itself, in the program's second thread.
        let beat = try it.practice.address("beat")
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 2, address: beat, bytes: littleEndian(Int64(1_000_000)), way: .onlyGrows(.int64))])), .holding(1))
        XCTAssertTrue(it.rig.waitFor { (try? it.say("beat")).flatMap { Int64($0) } ?? 0 > 1_000_002 }, "it goes on from there")
    }

    /// #3457: the tool joins the held bits with what the program has beside them at each turn.
    func testOnlyTheBitsOfTheMaskAreHeld() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32"), bits = try XCTUnwrap(KeptBits(first: 6, count: 3))
        _ = try it.practice.child.ask("set i32 0")
        // Bits 6 and 8, over two bytes.
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: [0x40, 0x01], way: .onlyBits(bits.mask))])), .holding(1))
        XCTAssertTrue(try it.until("i32", "320"))
        for (there, kept) in [("65535", "65407"), ("5", "325"), ("1024", "1344")] {
            _ = try it.practice.child.ask("set i32 \(there)")
            XCTAssertTrue(try it.until("i32", kept), there)
        }
        XCTAssertTrue(it.turns())
        let count = it.seam.putBack.value
        XCTAssertTrue(it.turns())
        XCTAssertEqual(it.seam.putBack.value, count, "nothing is written while its bits are right")
        XCTAssertEqual(try it.ask(.letGo([1])), .holding(0))
    }

    func testTheWaysOfEachKindOfNumber() {
        func way(_ bytes: [UInt8], _ now: [UInt8], _ way: MemoryHold.Way) -> [UInt8]? {
            var row = MemoryHold(id: 1, address: 1, bytes: bytes, way: way)
            let wanted = row.wanted(over: now)
            XCTAssertEqual(row.bytes, wanted ?? now, "it holds what lies there afterwards")
            return wanted
        }
        func check<T: BitwiseCopyable>(_ type: ValueType, _ low: T, _ high: T) {
            let (low, high) = (littleEndian(low), littleEndian(high))
            XCTAssertEqual(way(low, high, .onlyGrows(type)), nil, "\(type)")
            XCTAssertEqual(way(high, low, .onlyGrows(type)), high, "\(type)")
            XCTAssertEqual(way(high, low, .onlyFalls(type)), nil, "\(type)")
            XCTAssertEqual(way(low, high, .onlyFalls(type)), low, "\(type)")
            XCTAssertEqual(way(low, high, .exactly), low, "\(type)")
            XCTAssertEqual(way(low, low, .exactly), nil, "\(type)")
        }
        check(.int8, Int8(-1), Int8(1)); check(.uint8, UInt8(1), UInt8(255)); check(.int16, Int16(-1), Int16(256)); check(.uint16, UInt16(255), UInt16(65_280))
        check(.int32, Int32(-1), Int32(256)); check(.uint32, UInt32(255), UInt32.max); check(.int64, Int64(-1), Int64(256)); check(.uint64, UInt64(255), UInt64.max)
        check(.float, Float(-2.5), Float(1.5)); check(.double, -2.5, 1.5)
        XCTAssertEqual(way(littleEndian(1.5), littleEndian(Double.nan), .onlyGrows(.double)), littleEndian(1.5), "no number at all is put back")
        XCTAssertEqual(way(littleEndian(1.5), littleEndian(Double.nan), .onlyFalls(.double)), littleEndian(1.5))
    }

    func testTheFirstFailureLetsARowGoAndTheOthersGoOn() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32"), base = try it.practice.made("region 4"), page = UInt64(getpagesize())
        let rows = [MemoryHold(id: 9, address: base + page, bytes: [1]), MemoryHold(id: 4, address: place, bytes: littleEndian(Int32(5))), MemoryHold(id: 7, address: base + 2 * page, bytes: [1])]
        XCTAssertEqual(try it.ask(.hold(rows)), .holding(3))
        XCTAssertTrue(it.turns(rows: 3))
        _ = try it.practice.child.ask("hide 1")
        XCTAssertEqual(try it.nextNews(), .letGo(id: 9, .protected))
        _ = try it.practice.child.ask("drop 2")
        XCTAssertEqual(try it.nextNews(), .letGo(id: 7, .nothingThere))
        _ = try it.practice.child.ask("set i32 6")
        XCTAssertTrue(try it.until("i32", "5"), "the third goes on")
        XCTAssertEqual(try it.ask(.letGo([9])), .holding(1), "one that is gone already is no fault")
        XCTAssertEqual(it.news.count, 2, "each told once")
    }

    func testAHundredRowsAndASearchAtOnce() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let base = try it.practice.made("region 1")
        let rows = (0..<100).map { MemoryHold(id: UInt32($0), address: base + UInt64($0) * 8, bytes: [UInt8](repeating: 3, count: 8)) }
        XCTAssertEqual(try it.ask(.hold(rows)), .holding(100))
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 100, address: base, bytes: [1])])), .refused(.tooManyHolds))
        XCTAssertEqual(try it.ask(.hold([rows[0]])), .holding(100), "the same number again is no new row")
        XCTAssertTrue(it.turns(rows: 100))
        // A search over the shared libraries too: rows are looked at between its start and its end.
        let end = Date(timeIntervalSinceNow: 60)
        var isMet = false
        while !isMet, Date() < end {
            XCTAssertEqual(try it.ask(.scanStart(LabRule(.exact, .int64, first: "81985529216486895", locale: "en_US"), step: 1, .all)), .started)
            let from = it.seam.looks.value
            var isOver = false
            while !isOver {
                switch try it.rig.next() {
                case .news(.progress):
                    if !isMet, it.seam.looks.value >= from + 200 {
                        isMet = true
                        it.rig.say(.cancel())
                    }
                case .news(.scanDone), .news(.scanStopped(.cancelled, _, _)): isOver = true
                case let other: return XCTFail("\(String(describing: other))")
                }
            }
        }
        XCTAssertTrue(isMet)
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: base, count: 800)])), .pieces([[UInt8](repeating: 3, count: 800)]))
    }

    /// The numbers for the report. No limit: a slow Mac is no fault.
    func testHowLongATurnOfAHundredRowsTakes() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let writer = try practice.writer(), base = try practice.made("region 1"), bytes = [UInt8](repeating: 3, count: 8)
        for (what, isWritten) in [("all are right", false), ("all are written", true)] {
            var times: [Double] = []
            for _ in 0..<20 {
                let start = ContinuousClock.now
                for row in 0..<100 { _ = writer.keep(at: base + UInt64(row) * 8, count: 8) { _ in isWritten ? bytes : nil } }
                times.append(start.duration(to: .now) / .milliseconds(1))
            }
            times.sort()
            print("#3411: a turn of 100 rows, \(what): middle \(times[10]) ms, longest \(times[19]) ms")
        }
        XCTAssertEqual(practice.allHolds.count, 2000)
        XCTAssertEqual(practice.openHolds.count, 0)
    }

    // MARK: the end

    private enum End: CaseIterable { case stop, pipe, target }
    private func end(_ it: ChangeRig, _ how: End) {
        switch how {
        case .stop: it.rig.say(.stop)
        case .pipe: it.rig.close()
        case .target: it.ends.value?()
        }
        XCTAssertTrue(it.rig.waitFor { it.hand.isOver }, "\(how)")
    }
    private func assertLastWord(_ it: ChangeRig, _ how: End) throws {
        switch how {
        case .stop: XCTAssertEqual(try it.rig.next(), .stopped)
        case .pipe: break
        case .target: XCTAssertEqual(try it.rig.next(), .failed(.targetEnded))
        }
    }

    func testAnEndWhileMacOSAsksGivesTheLatePortBack() throws {
        for how in End.allCases {
            let wait = DispatchSemaphore(value: 0), given = Shared(0)
            let it = try ChangeRig(folder: tempDir()) { practice in
                wait.wait()
                defer { given.change { $0 += 1 } }
                return (KERN_SUCCESS, practice.controlPort())
            }
            defer { it.end() }
            it.say(it.change(try it.practice.address("i32"), 5, over: 111_111))
            XCTAssertTrue(it.rig.waitFor { it.rig.controls.value == 1 })
            end(it, how)
            try assertLastWord(it, how)
            XCTAssertEqual(it.rig.ended(), .done, "it does not wait for macOS")
            wait.signal()
            // Before the port has come the count is right too.
            XCTAssertTrue(it.rig.waitFor { given.value == 1 })
            it.assertOver("\(how)")
            XCTAssertEqual([it.seam.made.value, it.seam.all], [0, 0])
            XCTAssertEqual(try it.say("i32"), "111111")
        }
    }

    /// The write under way is finished and stays, the next two of its list are not begun, and the last word waits for it.
    func testAnEndInAWriteFinishesThatOneAndBeginsNoOther() throws {
        for how in End.allCases {
            let it = try ChangeRig(folder: tempDir()), wait = DispatchSemaphore(value: 0)
            defer { it.end() }
            let place = try it.practice.address("i32"), other = try it.practice.address("i64")
            it.seam.before.value = { wait.wait() }
            let list = [MemoryChange(address: place, new: littleEndian(Int32(5)), expected: littleEndian(Int32(111_111)))]
                + [Int64(7), 8].map { MemoryChange(address: other, new: littleEndian($0), expected: littleEndian(Int64(1_111_111_111_111))) }
            it.say(.change(list))
            it.say(.hold([MemoryHold(id: 1, address: other, bytes: littleEndian(Int64(9)))]))
            XCTAssertTrue(it.rig.waitFor { it.seam.writes.value == 1 })
            end(it, how)
            XCTAssertTrue(it.rig.exit.value == nil, "it waits for the write")
            for _ in 0..<3 { wait.signal() }
            try assertLastWord(it, how)
            it.assertOver("\(how)")
            XCTAssertEqual([it.seam.writes.value, it.seam.looks.value], [1, 0])
            XCTAssertEqual([try it.say("i32"), try it.say("i64")], ["5", "1111111111111"])
        }
    }

    /// A write that hangs (memory on a disk that does not answer) keeps nobody waiting for ever, and none follows it.
    func testAnEndDoesNotWaitForEverForAWrite() throws {
        let it = try ChangeRig(folder: tempDir(), limits: { $0.leave = 0.05 }), wait = DispatchSemaphore(value: 0)
        defer { it.end() }
        let place = try it.practice.address("i32")
        it.seam.before.value = { wait.wait() }
        it.say(it.change(place, 5, over: 111_111))
        it.say(it.change(place, 6, over: 5))
        XCTAssertTrue(it.rig.waitFor { it.seam.writes.value == 1 })
        end(it, .stop)
        XCTAssertEqual(try it.rig.next(), .stopped)
        XCTAssertEqual(it.rig.ended(), .done)
        wait.signal()
        wait.signal()
        it.assertOver("a write that hangs")
        XCTAssertEqual(it.seam.writes.value, 1)
    }

    func testAnEndWhileRowsAreHeldLetsThemGo() throws {
        for how in End.allCases {
            let it = try ChangeRig(folder: tempDir())
            defer { it.end() }
            XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: it.practice.address("i32"), bytes: littleEndian(Int32(5)))])), .holding(1))
            XCTAssertTrue(it.turns())
            end(it, how)
            try assertLastWord(it, how)
            it.assertOver("\(how)")
            XCTAssertEqual(try it.say("i32"), "5", "it stays as it was changed")
            XCTAssertEqual(try it.practice.child.ask("set i32 6"), "ok i32 6")
            usleep(50_000)
            XCTAssertEqual(try it.say("i32"), "6")
        }
    }

    /// The program is gone before the watch says so.
    func testAWriteOrAHeldRowThatFindsTheProgramGoneIsTheEnd() throws {
        for isHeld in [true, false] {
            let it = try ChangeRig(folder: tempDir())
            defer { it.end() }
            let place = try it.practice.address("i32"), hold = LabCall.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])
            XCTAssertEqual(try it.ask(isHeld ? hold : it.change(place, 5, over: 111_111)), isHeld ? .holding(1) : .changed([.written(old: littleEndian(Int32(111_111)))]))
            it.practice.child.kill()
            if !isHeld {
                _ = it.practice.child.ends()
                it.say(it.change(place, 6, over: 5))
            }
            XCTAssertEqual(try it.rig.next(), .failed(.targetEnded))
            XCTAssertEqual(it.rig.ended(), .done)
        }
    }

    /// #3420: a real exec under a held row, with no watch to tell of it (the rig's never does). The room lies at the same address
    /// in every start of the practice program, and the new one says itself what it holds.
    func testAHeldValueIsNotWrittenIntoTheProgramThatAnExecMakes() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        func room() throws -> [Substring] { try it.practice.child.ask("room").split(separator: " ") }
        let first = try room(), mark = "0x524f4f4d00000000"
        guard first.count == 4, let place = PracticeRig.hex(first[2]) else { return XCTFail("\(first)") }
        XCTAssertEqual(first[3], Substring(mark))
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int64(5)))])), .holding(1))
        XCTAssertTrue(it.rig.waitFor { it.seam.putBack.value == 1 })
        XCTAssertEqual(try room().last, "0x5", "without an exec the value is put back")

        let ready = try it.practice.child.ask("again")
        XCTAssertTrue(ready.hasPrefix("ready \(it.practice.child.pid) "), ready)
        XCTAssertEqual(try it.rig.next(), .failed(.targetEnded))
        it.assertOver("an exec")
        let after = try room()
        XCTAssertEqual(after.dropFirst(2).first, first[2], "the same address")
        XCTAssertEqual(after.last, Substring(mark), "nothing of the new program was changed")
        XCTAssertEqual(it.seam.putBack.value, 1)
        // For the report: what macOS made of the port.
        let port = it.practice.task, now = MachCalls().identity(port)
        print("#3420: after the exec the old port is \(PracticeRig.isDeadName(port) ? "dead" : "no dead name"), its identity \(String(describing: now)), before \(it.practice.identity)")
        XCTAssertNotEqual(now, it.practice.identity)
    }

    // MARK: the port, and nothing behind a failure (#3420)

    func testAnotherProgramAtThePidBeforeTheFirstChangeIsTheEndAndNoPortIsAskedFor() throws {
        for isHold in [false, true] {
            let it = try ChangeRig(folder: tempDir())
            defer { it.end() }
            let place = try it.practice.address("i32")
            it.facts.change { $0.version &+= 1 }
            it.say(isHold ? .hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))]) : it.change(place, 5, over: 111_111))
            XCTAssertEqual(try it.rig.next(), .failed(.anotherProgram))
            it.assertOver("another program at the pid")
            XCTAssertEqual([it.rig.controls.value, it.seam.made.value], [0, 0])
            XCTAssertEqual(try it.say("i32"), "111111")
        }
    }

    /// The hand alone, so that no server ends it: what stands behind a failure is dropped by the hand itself. No process is touched.
    func testNothingBehindAFailureAsksForThePortAgain() throws {
        final class Gone: LabWriting {
            let writes = Shared(0)
            func write(_ bytes: [UInt8], at address: UInt64, expecting old: [UInt8]?) -> WriteAnswer {
                writes.change { $0 += 1 }
                return .gone
            }
            func keep(at address: UInt64, count: Int, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer? { .gone }
            func pause() -> PauseAnswer { .gone }
        }
        // The second change stands on the hand's queue when the first fails, or waits for the port with it.
        for isWaiting in [false, true] {
            let writer = Gone(), asked = Shared(0), replies = Shared<[LabReply]>([]), failures = Shared<[LabFailure]>([]), go = DispatchSemaphore(value: 0)
            var system = LabToolRig.system()
            system.controlPort = { _ in
                asked.change { $0 += 1 }
                go.wait()
                go.signal()
                return (KERN_SUCCESS, mach_port_t.max - 1)   // no port: the writer below never touches it
            }
            system.writer = { _, _ in writer }
            let target = LabToolRig.target, yes = LabYes(LabAbout(target: target, session: .none), .change), later = Shared<(@Sendable () -> Void)?>(nil)
            let hand = LabHand(TargetIdentity(pid: target.pid, version: target.version), system: system, limits: LabServerLimits(), onNews: { _ in }, onFailure: { why in
                later.value?()   // on the hand's queue, before the test hears of it
                failures.change { $0.append(why) }
            })
            let change: @Sendable () -> Void = { [weak hand] in hand?.change([MemoryChange(address: 1, new: [1], expected: [0])], yes) { reply in replies.change { $0.append(reply) } } }
            if isWaiting { change() } else { later.value = { later.value = nil; change() } }
            change()
            go.signal()
            let failed = expectation(description: "failed")
            Thread.detachNewThread {
                while failures.value.isEmpty { usleep(1000) }
                failed.fulfill()
            }
            wait(for: [failed], timeout: 60)
            // Behind the second change.
            let passed = expectation(description: "passed")
            hand.letGo([1]) { _ in passed.fulfill() }
            wait(for: [passed], timeout: 60)
            XCTAssertEqual(asked.value, 1, "waiting: \(isWaiting)")
            XCTAssertEqual(writer.writes.value, 1, "waiting: \(isWaiting)")
            XCTAssertEqual(failures.value, [.targetEnded], "waiting: \(isWaiting)")
            XCTAssertEqual(replies.value, [], "waiting: \(isWaiting)")
            XCTAssertTrue(hand.isOver)
        }
    }

    func testADamagedCallIsTheEndAndLetsTheRowsGo() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.ask(.hold([MemoryHold(id: 1, address: place, bytes: littleEndian(Int32(5)))])), .holding(1))
        XCTAssertTrue(it.turns())
        var frame = LabWire.frame(.call(2, it.change(place, 6, over: 5)))
        frame[frame.count - 12] = 1   // the lengths do not add up
        frame[4 + 2 + 4 + 1 + 4 + 8 + 3] = 9
        it.rig.say(raw: frame)
        XCTAssertEqual(it.rig.ended(), .broken)
        let count = it.seam.all
        XCTAssertEqual(it.seam.dropped.value, 1)
        usleep(100_000)
        XCTAssertEqual(it.seam.all, count)
    }

    // MARK: the wire

    func testTheLimitsAreCheckedAtBothEnds() throws {
        XCTAssertEqual(MemoryChange.longest, MachWriter.mostBytes)
        func change(_ count: Int, _ expected: Int? = nil) -> MemoryChange { MemoryChange(address: 1, new: [UInt8](repeating: 1, count: count), expected: [UInt8](repeating: 2, count: expected ?? count)) }
        func hold(_ id: UInt32, _ count: Int, _ way: MemoryHold.Way = .exactly) -> MemoryHold { MemoryHold(id: id, address: 1, bytes: [UInt8](repeating: 1, count: count), way: way) }
        let good: [LabCall] = [
            .change(Array(repeating: change(65_536), count: 4)), .change(Array(repeating: change(1024), count: 256)), .change([change(1)]),
            .hold((0..<100).map { hold($0, 1024) }), .hold([hold(1, 8, .onlyGrows(.double))]), .letGo(Array(repeating: 1, count: 100)),
        ]
        let bad: [LabCall] = [
            .change([]), .change(Array(repeating: change(1), count: 257)), .change([change(65_537)]), .change([change(0)]), .change([change(2, 1)]), .change([change(1, 0)]),
            .change(Array(repeating: change(65_536), count: 4) + [change(1)]), .hold([]), .hold((0..<101).map { hold($0, 1) }), .hold([hold(1, 1025)]), .hold([hold(1, 0)]),
            .hold([hold(1, 1), hold(1, 1)]), .hold([hold(1, 4, .onlyGrows(.double))]), .hold([hold(1, 9, .onlyFalls(.int64))]), .letGo([]), .letGo(Array(repeating: 1, count: 101)),
        ]
        let client = MemoryToolClient(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab), spawner: { _, _ in nil }, onEvent: { _ in })
        for (calls, fits) in [(good, true), (bad, false)] {
            for call in calls {
                XCTAssertEqual(call.fits, fits, "\(call)")
                XCTAssertTrue(call.makesSense)
                var decoder = LabDecoder(longest: LabWire.longestCall)
                decoder.push(LabWire.frame(.call(1, call)))
                if fits { XCTAssertEqual(try decoder.next(), .call(1, call)) } else { XCTAssertThrowsError(try decoder.next(), "\(call)") }
            }
        }
        XCTAssertEqual(client.answer(bad[0]), .failure(.notOpen))
        let most = LabReply.changed(Array(repeating: .written(old: [UInt8](repeating: 1, count: 1024)), count: 256))
        XCTAssertLessThan(LabWire.frame(.reply(1, most)).count, LabWire.longestReply)
    }

    /// Any byte changed, or the end cut off: refused, or another value.
    func testADamagedMessageIsRefusedOrAnotherOne() {
        let number = MemoryHold(id: 1, address: 2, bytes: [1, 2, 3, 4], way: .onlyGrows(.int32))
        let all: [LabMessage] = [.call(1, .change([MemoryChange(address: 5, new: [1, 2], expected: [3, 4])])), .call(1, .hold([number])), .call(1, .hold([MemoryHold(id: 1, address: 2, bytes: [9])])),
                                 .call(1, .letGo([7])), .call(1, .askToChange), .call(1, .takeBack), .reply(1, .holding(3)), .reply(1, .asking), .news(.mayChange(.no)), .news(.letGo(id: 3, .protected)),
                                 .reply(1, .changed([.written(old: [1]), .otherBytes([2]), .notWritable(.refused), .notConfirmed(now: nil)]))]
        func read(_ body: [UInt8]) -> LabMessage? {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(StageFrame.wrap(body))
            return try? decoder.next()
        }
        for message in all {
            let body = Array(LabWire.frame(message).dropFirst(4))
            XCTAssertEqual(read(body), message)
            for at in body.indices {
                XCTAssertTrue(read(Array(body.prefix(at))) == nil, "\(message) cut at \(at)")
                for bit in 0..<8 {
                    var other = body
                    other[at] ^= 1 << bit
                    XCTAssertNotEqual(read(other), message, "\(message) at \(at)")
                }
            }
            XCTAssertTrue(read(body + [0]) == nil, "\(message) and one more")
        }
    }

    // MARK: the real tool

    func testChangingAndHoldingOverTheRealPipe() throws {
        let practice = try PracticeRig(), tool = LabRealTool()
        defer { practice.end() }
        let client = try tool.client("change", on: practice, folder: tempDir(), ports: 2)
        client.start()
        try tool.opened()
        XCTAssertNotNil(tool.events.first { $0 == .news(.mayChange(.yes)) }, tool.story)
        XCTAssertEqual(tool.asked.value, 1, "the read port alone")
        let place = try practice.address("i32"), old = littleEndian(Int32(111_111)), new = littleEndian(Int32(5))
        XCTAssertEqual(client.answer(.change([MemoryChange(address: place, new: new, expected: old)])), .success(.changed([.written(old: old)])), tool.story)
        XCTAssertEqual(tool.asked.value, 2)
        XCTAssertEqual(try practice.child.ask("say i32"), "ok i32 5")
        XCTAssertEqual(client.answer(.change([MemoryChange(address: place, new: new, expected: old)])), .success(.changed([.otherBytes(new)])))
        XCTAssertEqual(client.answer(.change([])), .failure(.tooMuch))
        XCTAssertEqual(client.answer(.hold([MemoryHold(id: 1, address: place, bytes: new)])), .success(.holding(1)))
        _ = try practice.child.ask("set i32 6")
        let end = Date(timeIntervalSinceNow: 60)
        while try practice.child.ask("say i32") != "ok i32 5", Date() < end { usleep(5000) }
        XCTAssertEqual(try practice.child.ask("say i32"), "ok i32 5")
        client.stop()
        XCTAssertEqual(tool.events.end, .ended(.stopped))
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue)
        XCTAssertEqual(try practice.child.ask("set i32 6"), "ok i32 6")
        usleep(250_000)
        XCTAssertEqual(try practice.child.ask("say i32"), "ok i32 6", "nothing holds it any more")
        XCTAssertEqual(practice.suspendCount, 0)
    }
}
