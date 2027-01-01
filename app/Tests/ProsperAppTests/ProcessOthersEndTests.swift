import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProcessHelperAppSide
@testable import ProcessHelperCore
@testable import ProsperApp
@testable import StatsCore

/// #3670: End and Force End for programs of root and other users. The programs, the helper and the password are made up; a signal is written
/// down and goes nowhere.
@MainActor
final class ProcessOthersEndTests: XCTestCase {
    /// ProcessOthersPriorityTests has it too.
    @MainActor final class Rig {
        let wire: HelperActingTests.Wire, fake: FakeSignals, clock = HandClock(), long = HandClock()
        var actions: ProcessActions!
        var said: [String] = [], looks = 0, reads = 0, version: Int32 = 1, untold: Set<Int32> = [], keys = 0
        var others: ProcessOthersEnd? { actions.others }

        init(_ rows: [ProcessRow], roots: Set<pid_t>, wire: HelperActingTests.Wire = .init(), client: ProcessHelperClient? = nil, isNeeded: Bool = true) {
            (self.wire, fake) = (wire, FakeSignals(rows))
            fake.roots = roots
            var signals = fake.signals
            let fake = fake, clock = clock, long = long
            signals.start = { fake.roots.contains($0) ? nil : fake.starts[$0] }     // as macOS: nothing about programs of others
            if !isNeeded { signals.suspendRefusal = { _ in nil } }
            actions = ProcessActions(signals: signals, pause: { try await clock.wait($0) })
            let others = ProcessOthersEnd(client ?? wire.client()) { "the switch is off" }
            others.start = { fake.starts[$0] }
            others.program = { [weak self] in
                guard let self, !untold.contains($0) else { return nil }
                reads += 1
                return ProcessHelperProgram(pid: $0, uniqueID: UInt64(1_000 + $0), pidVersion: version)
            }
            others.pause = { try await long.wait($0) }
            actions.others = others
            actions.announce = { [weak self] in self?.said.append($0) }
            actions.onWaited = { [weak self] in self?.looks += 1 }
            actions.giveKeys = { [weak self] in self?.keys += 1 }
            actions.take(rows, [])
        }
        func id(_ pid: Int32) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0) }
        func ask(_ pids: [Int32]) { ask(.end, pids) }
        func ask(_ action: ProcessAction, _ pids: [Int32]) { actions.ask(action, pids.map(id)) }
        /// Asks, says yes, and the step of the helper waits.
        func begin(_ pids: [Int32], holding step: String) async {
            wire.next(step, .hold)
            ask(pids)
            actions.answer(true)
            await eventually("\(step) is sent") { self.wire.times(step) == 1 }
        }
        func ends(line: UInt = #line) async { await eventually("the run is over", line: line) { self.others?.count == 0 } }
        var notes: [String] { actions.notes.map(\.text) }
    }
    private static func named(_ name: String, _ pid: Int32) -> String { "\u{2068}\(name)\u{2069} (\(pid))" }
    private let rows = [fakeProcess(13, name: "app"), fakeProcess(15, name: "other"), fakeProcess(16, name: "rootd"), fakeProcess(17, name: "guestd")]
    private static let old = OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 2)
    private static let steps = ["info", "begin", "add", "approve", "perform"]

    // MARK: the question

    func testOwnProgramsAloneAreAsBefore() async {
        let r = Rig(rows, roots: [16, 17])
        r.ask([13, 15])
        XCTAssertEqual(r.actions.question, EndQuestion(action: .end, targets: [EndTarget(id: r.id(13), name: "app"), EndTarget(id: r.id(15), name: "other")], refused: []))
        XCTAssertEqual(r.said, ["End 2 programs? app (13) other (15) They are asked to quit. Unsaved work may be lost."])
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["13 TERM", "15 TERM"])
        XCTAssertTrue(r.actions.othersCard == nil)
        XCTAssertEqual(r.wire.sent, [])
        XCTAssertEqual(r.reads, 0)
    }

    func testOneOfRootFromTheQuestionToForceEnd() async {
        let r = Rig(rows, roots: [16, 17])
        r.actions.select([r.id(16)])
        XCTAssertTrue(r.actions.selection.canEnd)
        r.ask([16])
        XCTAssertEqual(r.actions.question?.title, "End \(Self.named("rootd", 16))?")
        XCTAssertEqual(r.actions.question?.names, [])
        XCTAssertEqual(r.actions.question?.othersNames, [])
        XCTAssertEqual(r.actions.question?.othersLine, "It belongs to macOS or another user. macOS asks for an administrator's password.")
        XCTAssertEqual(r.actions.question?.warning, "It is asked to quit. Unsaved work may be lost.")
        XCTAssertTrue(r.actions.question?.risk == nil)
        XCTAssertEqual(r.wire.sent, [], "nothing before the yes")
        r.wire.next("approve", .hold)
        r.actions.answer(true)
        XCTAssertEqual(r.actions.othersCard, OthersCard(names: [Self.named("rootd", 16)]))
        XCTAssertEqual(r.actions.othersCard?.verb, "")
        XCTAssertEqual(r.said.last, "Waiting for macOS \(Self.named("rootd", 16)) macOS asks for an administrator's password in a window of its own.")
        await eventually("asked") { r.wire.times("approve") == 1 }
        r.ask([15])
        XCTAssertTrue(r.actions.question == nil, "one thing at a time in a window")
        r.wire.answer("approve")
        await r.ends()
        XCTAssertEqual(r.wire.sent, ["info", "begin end", "add 7 16 1016 1", "approve 7 1", "perform 7"])
        XCTAssertTrue(r.actions.othersCard == nil)
        XCTAssertEqual(r.fake.sent, [], "never a signal of the app's own")
        XCTAssertEqual(r.notes, [], "it was asked to end, and that is not that it has")
        await eventually("the look") { r.clock.waits == [ProcessActions.patience] }
        await eventually("the 120 seconds are over with the run") { r.long.cancelled == 1 }
        r.clock.go()
        await eventually("said") { r.notes == ["rootd (16) is still running 5 seconds after End"] }
        XCTAssertEqual(r.actions.notes.map(\.offersForce), [true])
        XCTAssertEqual(r.actions.failed, [], "no Try Again")
        r.ask(.forceEnd, [16])
        XCTAssertEqual(r.actions.question?.risk, "This Mac may lose work, start a service again by itself, or log you out.")
        XCTAssertEqual(r.wire.times("begin"), 1, "a new question and a new password")
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.wire.sent.suffix(5), ["info", "begin forceEnd", "add 7 16 1016 1", "approve 7 2", "perform 7"])
        XCTAssertEqual(r.notes, [], "the line that asked has gone")
    }

    func testOneQuestionForOwnAndOthers() async {
        let rows = rows + [ProcessRow(id: ProcessIdentity(pid: 18, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 0, user: "root", state: .running, nice: 0,
                                      name: "helperd", path: "/usr/libexec/helperd", numbers: nil, rates: nil)]
        let r = Rig(rows, roots: [16, 17, 18])
        await r.begin([18, 13, 16, 15], holding: "approve")
        XCTAssertEqual(r.fake.sent, ["13 TERM", "15 TERM"], "the person's own at once")
        XCTAssertEqual(r.said.first, "End 4 programs? app (13) other (15) These belong to macOS or another user. macOS asks for an administrator's password. "
                       + "\(Self.named("helperd", 18)) \(Self.named("rootd", 16)) They are asked to quit. Unsaved work may be lost. "
                       + "This Mac may lose work, start a service again by itself, or log you out.")
        XCTAssertEqual(r.actions.othersCard?.names, [Self.named("helperd", 18), Self.named("rootd", 16)])
        XCTAssertEqual(r.wire.sent.filter { $0.hasPrefix("add") }, ["add 7 18 1018 1", "add 7 16 1016 1"], "what the card lists, in its order")
        r.wire.answer("approve")
        await r.ends()
        r.actions.clearNotes()
        r.ask([13, 16])
        XCTAssertEqual(r.actions.question?.othersLine, "This one belongs to macOS or another user. macOS asks for an administrator's password.")
        XCTAssertEqual(r.actions.question?.othersNames, [Self.named("rootd", 16)])
        r.actions.answer(false)
        XCTAssertEqual(r.wire.times("begin"), 1, "a no sends nothing")
    }

    func testTheSwitchIsOff() async {
        let r = Rig(rows, roots: [16])
        r.wire.flag.set(false)
        r.actions.select([r.id(16)])
        XCTAssertEqual(r.actions.selection, EndSelection(count: 1, refusal: "belongs to root; the switch is off"))
        r.ask([16])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, ["rootd (16) was left alone: belongs to root; the switch is off"])
        r.ask([15, 16])
        XCTAssertEqual(r.actions.question?.leftOut, ["rootd (16) is left alone: belongs to root; the switch is off"])
        XCTAssertEqual(r.actions.question?.others, OthersAsked())
        r.actions.answer(false)
        XCTAssertEqual(r.reads, 0)
        r.wire.flag.set(true)
        r.actions.take(rows, [])
        XCTAssertTrue(r.actions.selection.canEnd, "turned on meanwhile")
        XCTAssertEqual(r.wire.sent, [])
    }

    /// #3688: on macOS 15.0 to 15.3 the helper refuses every act, so nobody is asked first. The switch is on.
    func testAMacOSThatIsTooOldIsToldBefore() async {
        let wire = HelperActingTests.Wire(), r = Rig(rows, roots: [16], wire: wire, client: wire.client(system: Self.old)), why = "belongs to root; this needs macOS 15.4 or later"
        r.actions.select([r.id(16)])
        XCTAssertEqual(r.actions.selection, EndSelection(count: 1, refusal: why))
        for title in ["End", "Force End"] {
            let item = ProcessTableController.rowMenu([r.id(16)], r.actions).items.first { $0.title.hasPrefix(title) }
            XCTAssertEqual(item?.isEnabled, false, title)
            XCTAssertEqual(item?.toolTip, "\(title) is not possible: \(why)")
        }
        r.ask([16])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, ["rootd (16) was left alone: \(why)"])
        r.ask([15, 16])
        XCTAssertEqual(r.actions.question?.leftOut, ["rootd (16) is left alone: \(why)"], "said in the question, before the own one is ended")
        XCTAssertEqual(r.actions.question?.others, OthersAsked())
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["15 TERM"])
        XCTAssertTrue(r.actions.othersCard == nil)
        wire.flag.set(false)
        XCTAssertEqual(r.actions.others?.words("belongs to root"), why, "the switch would not help")
        XCTAssertEqual([r.reads, wire.sent.count], [0, 0])
        r.actions.stop()
    }

    /// The words of the real windows, by the state of their switch.
    func testWhereTheSwitchIs() async {
        let rig = SwitchRig(), details = ProcessDetailWindows(allFacts: rig.model), actions = ProcessActions(signals: FakeSignals([]).signals, pause: { _ in })
        details.lendOthers(actions)
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root", "a build without the helper")
        await rig.live()
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root; \u{201C}Show Facts of All Programs\u{201D} in the menu Tools is off")
        XCTAssertEqual(actions.others?.words("owner unknown"), "owner unknown", "no switch helps")
        XCTAssertEqual(actions.others?.takes("belongs to another user"), false)
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        XCTAssertEqual(actions.others?.takes("belongs to another user"), true)
        XCTAssertEqual(actions.others?.takes("owner unknown"), false)
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root")
    }

    /// #3688: a build without the helper names no macOS that would help.
    func testWhereTheSwitchIsOnAnOldMacOS() async {
        let rig = SwitchRig(system: Self.old), details = ProcessDetailWindows(allFacts: rig.model), actions = ProcessActions(signals: FakeSignals([]).signals, pause: { _ in })
        details.lendOthers(actions)
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root")
        await rig.live()
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root; this needs macOS 15.4 or later")
        XCTAssertEqual(actions.others?.words("owner unknown"), "owner unknown", "no macOS helps")
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        XCTAssertEqual(actions.others?.takes("belongs to root"), false)
        XCTAssertEqual(actions.others?.words("belongs to root"), "belongs to root; this needs macOS 15.4 or later")
    }

    func testEightAndMore() async {
        let many = (0..<10).map { fakeProcess(Int32(20 + $0), name: "d\($0)") }, r = Rig(many, roots: Set(20..<30))
        r.ask(Array(20..<28))
        XCTAssertTrue(r.actions.question?.tooMany == nil)
        XCTAssertEqual(r.actions.question?.othersNames.count, 8)
        r.actions.answer(false)
        r.ask(Array(20..<30))
        XCTAssertEqual(r.actions.question?.title, "End 8 programs?")
        XCTAssertEqual(r.actions.question?.tooMany, "Left out, because one password is for 8 programs at most: d8 (28), d9 (29)")
        XCTAssertEqual(r.said.last?.contains("d9 (29)"), true)
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.wire.sent.filter { $0.hasPrefix("add") }, (20..<28).map { "add 7 \($0) \(1_000 + $0) 1" })
    }

    func testTheNumbersAreThoseOfTheQuestion() async {
        let r = Rig(rows, roots: [16, 17])
        r.fake.starts[16] = 99
        r.ask([16])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, ["rootd (16) was left alone: it has ended"], "its number is another program's now")
        r.untold = [17]
        r.ask([17])
        XCTAssertEqual(r.notes.last, "guestd (17) was left alone: macOS does not tell its numbers")
        r.untold = []
        let before = r.reads
        r.ask([17])
        r.version = 2
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.reads, before + 1, "not read again for the yes")
        XCTAssertEqual(r.wire.sent.filter { $0.hasPrefix("add") }, ["add 7 17 1017 1"])
    }

    func testWithoutTheQuestionOnlyForOwn() async {
        func own(_ pid: Int32, _ name: String) -> ProcessRow {
            ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 12, userID: getuid(), user: "example", state: .running, nice: 0,
                       name: name, path: "/Users/example/\(name)", numbers: nil, rates: nil)
        }
        let r = Rig([own(15, "other"), own(16, "rootd")], roots: [16], isNeeded: false)
        r.actions.asks = { false }
        r.ask([15])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["15 TERM"], "control: at once")
        r.ask([16])
        XCTAssertEqual(r.actions.question?.othersLine == nil, false, "no password window out of nowhere")
        XCTAssertEqual(r.wire.sent, [])
    }

    func testWhatLeavesOthersAlone() {
        let rows = rows + [fakeProcess(18, parent: 13, name: "below"), fakeProcess(19, name: "WindowServer")], r = Rig(rows, roots: [16, 18, 19])
        r.actions.ask(.end, tree: true, [r.id(13)])
        XCTAssertEqual(r.actions.question?.leftOut, ["below (18) is left alone: belongs to root"])
        XCTAssertEqual(r.actions.question?.others, OthersAsked())
        r.actions.answer(false)
        for action in [ProcessAction.suspend, .resume, .restart] {
            r.ask(action, [16])
            XCTAssertTrue(r.actions.question == nil, "\(action)")
        }
        r.actions.clearNotes()
        r.ask([19])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, ["WindowServer (19) was left alone: protected: WindowServer"], "refused before anything is asked")
        XCTAssertEqual(r.wire.sent, [])
    }

    // MARK: what comes out

    func testEachOutcome() async {
        let heading = "2 programs of macOS or another user: "
        let refusals: [(String, HelperResult, String?)] = [
            ("approve", .declined, nil), ("approve", .timeout, heading + "Nobody answered macOS in time, so nothing was done. Try again."),
            ("begin", .busy, heading + "Another question is open, or three were declined in a row. Nothing was done. Try again in a minute."),
            ("approve", .needsNewerMacOS, heading + "This needs macOS 15.4 or later. Nothing was done."),
        ]
        for (step, result, text) in refusals {
            let r = Rig(rows, roots: [16, 17])
            r.wire.next(step, .say(result))
            r.ask([16, 17])
            r.actions.answer(true)
            await r.ends()
            XCTAssertEqual(r.notes, [text].compactMap { $0 }, "\(result)")
            XCTAssertEqual(r.actions.failed, [])
            XCTAssertTrue(r.actions.othersCard == nil)
            XCTAssertEqual(r.keys, 2, "the table has the keys again")
            XCTAssertEqual(r.clock.waits, [])
        }
        let r = Rig(rows + [fakeProcess(18, name: "third")], roots: [16, 17, 18])
        r.wire.set(results: [.gone, .done, .protectedByMacOS])
        r.ask([16, 17, 18])
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.notes, ["\(Self.named("rootd", 16)) was left alone: it has ended or is another program now.",
                                 "\(Self.named("third", 18)) was left alone: macOS does not allow it."])
        XCTAssertEqual(r.looks, 1, "the list is read")
        await eventually("one look") { r.clock.waits.count == 1 }
        r.fake.end(17)
        r.clock.go()
        await eventually("looked") { r.looks == 2 }
        XCTAssertEqual(r.notes.count, 2, "it has ended")
    }

    func testNothingIsSentAfterNotKnown() async {
        let r = Rig(rows, roots: [16])
        r.wire.next("perform", .lose)
        r.ask([16])
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.notes, ["\(Self.named("rootd", 16)): The helper gave no answer, so it is not known what was done. Look at the list again."])
        XCTAssertEqual(r.looks, 1)
        XCTAssertEqual(r.actions.notes.map { $0.offersForce || $0.more != nil || $0.again != nil }, [false])
        r.actions.tryAgain()
        r.actions.take(rows, [])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual([r.wire.times("begin"), r.wire.times("perform")], [1, 1])
    }

    func testGoOnWithoutIt() async throws {
        let r = Rig(rows + [fakeProcess(18, name: "third")], roots: [16, 17, 18])
        r.wire.next("add", .twice)
        r.wire.next("add", .say(.protectedProgram))
        r.ask([16, 17, 18])
        r.actions.answer(true)
        await r.ends()
        let note = try XCTUnwrap(r.actions.notes.first)
        XCTAssertEqual(r.actions.notes.count, 1)
        XCTAssertTrue(note.text.hasPrefix("3 programs of macOS or another user: \(Self.named("guestd", 17)): Prosper leaves it alone"), note.text)
        XCTAssertEqual(note.id.pid, 17)
        XCTAssertEqual(note.more?.title, "Go On without It\u{2026}")
        XCTAssertEqual(r.wire.times("approve"), 0)
        r.actions.askMore(note)
        XCTAssertEqual(r.actions.question?.othersNames, [Self.named("rootd", 16), Self.named("third", 18)])
        XCTAssertEqual(r.wire.times("begin"), 1, "a new question first")
        r.actions.answer(true)
        await r.ends()
        XCTAssertEqual(r.wire.sent.suffix(5), ["begin end", "add 7 16 1016 1", "add 7 18 1018 1", "approve 7 1", "perform 7"])
        XCTAssertEqual(r.notes, [], "the line that asked has gone")

        let one = Rig(rows, roots: [16])
        one.wire.next("add", .say(.gone))
        one.ask([16])
        one.actions.answer(true)
        await one.ends()
        XCTAssertEqual(one.notes, ["\(Self.named("rootd", 16)) has ended or is another program now. Nothing was done."])
        XCTAssertTrue(one.actions.notes.first?.more == nil)
    }

    // MARK: each way out

    func testCancelInEachStep() async {
        for step in Self.steps {
            let r = Rig(rows, roots: [16])
            await r.begin([16], holding: step)
            r.actions.trying = [(.end, [r.id(15)])]
            r.others?.giveUp()
            XCTAssertTrue(r.actions.othersCard == nil, step)
            r.wire.answer(step)
            await r.ends()
            XCTAssertEqual(r.notes, [], step)
            XCTAssertEqual(r.wire.times("perform"), step == "perform" ? 1 : 0, step)
            XCTAssertEqual(r.wire.times("withdraw"), ["begin", "add", "approve"].contains(step) ? 1 : 0, step)
            XCTAssertTrue(r.actions.question == nil, "Cancel is for all that was still to come")
            // Too late to take it back: what was done is looked at as always.
            XCTAssertEqual(r.looks, step == "perform" ? 1 : 0, step)
            r.ask([16])
            r.actions.answer(true)
            await r.ends()
            XCTAssertEqual(r.wire.times("perform"), step == "perform" ? 2 : 1, "the place is free: \(step)")
        }
    }

    func testCancelJustAsItComesBackBusy() async {
        let r = Rig(rows, roots: [16])
        r.wire.next("approve", .say(.busy))
        await r.begin([16], holding: "info")
        r.wire.answer("info")
        // This thread is held, so the answer is there and cannot be taken yet.
        let end = Date(timeIntervalSinceNow: 5)
        while r.wire.times("approve") == 0, Date() < end { usleep(1_000) }
        usleep(50_000)
        XCTAssertEqual(r.actions.othersCard?.busy, nil)
        r.others?.giveUp()
        await r.ends()
        XCTAssertTrue(r.actions.othersCard == nil, "no card comes back")
        XCTAssertEqual(r.notes, [])
        XCTAssertEqual([r.wire.times("approve"), r.wire.times("perform")], [1, 0])
    }

    func testStoppedOrGoneInEachStep() async {
        for (step, isDropped) in Self.steps.flatMap({ [($0, false), ($0, true)] }) {
            let what = "\(step) \(isDropped)", r = Rig(rows, roots: [16]), client = r.wire.client(), other = Rig(rows, roots: [16], wire: r.wire, client: client)
            await other.begin([16], holding: step)
            weak var left = other.others
            if isDropped { other.actions = nil } else { other.actions.stop() }
            if isDropped { await eventually("nobody keeps it") { left == nil } }
            other.wire.answer(step)
            // Another window of the app, over the same client.
            let next = Rig(rows, roots: [16], wire: r.wire, client: client), before = r.wire.times("perform")
            await eventually("the place is free \(what)") {
                if next.others?.count == 0, next.actions.question == nil, r.wire.times("perform") == before {
                    next.actions.clearNotes()
                    next.ask([16])
                    next.actions.answer(true)
                }
                return r.wire.times("perform") > before
            }
            XCTAssertEqual(before, step == "perform" ? 1 : 0, what)
            if !isDropped {
                XCTAssertEqual(other.notes, [], what)
                XCTAssertTrue(other.actions.othersCard == nil, what)
                XCTAssertEqual(other.looks, 0, what)
            }
            await next.ends()
        }
    }

    func testBusyAndAskAgain() async {
        let r = Rig(rows, roots: [16])
        r.wire.next("approve", .say(.busy))
        r.ask([16])
        r.actions.answer(true)
        await eventually("busy") { r.actions.othersCard?.busy != nil }
        XCTAssertEqual(r.actions.othersCard?.warning, "Another question is open, or three were declined in a row. Nothing was done. Try again in a minute.")
        XCTAssertEqual(r.actions.othersCard?.verb, "Ask Again")
        XCTAssertEqual(r.said.last?.hasPrefix("macOS cannot ask now"), true)
        XCTAssertEqual(r.long.waits, [.seconds(120)])
        XCTAssertEqual(r.wire.times("approve"), 1, "never by itself")
        r.wire.next("approve", .hold)
        r.others?.askAgain()
        XCTAssertEqual(r.actions.othersCard?.title, "Waiting for macOS")
        r.others?.askAgain()
        await eventually("again") { r.wire.times("approve") == 2 }
        r.long.go()         // while macOS asks, its own limits count
        r.wire.answer("approve")
        await r.ends()
        XCTAssertEqual([r.wire.times("begin"), r.wire.times("approve"), r.wire.times("perform")], [1, 2, 1])
    }

    func testBusyIsGivenUp() async {
        // By the clock, by Cancel, and when the 120 seconds were over before macOS could not ask.
        for how in ["clock", "cancel", "late"] {
            let r = Rig(rows, roots: [16])
            r.wire.next("approve", .say(.busy))
            if how == "late" {
                await r.begin([16], holding: "info")
                await eventually("waits") { r.long.waits.count == 1 }
                r.long.go()
                try? await Task.sleep(for: .milliseconds(30))
                XCTAssertEqual(r.actions.othersCard?.busy, nil)
                XCTAssertEqual(r.others?.count, 1, "nobody ends a run in the middle")
                r.wire.answer("info")
            } else {
                r.ask([16])
                r.actions.answer(true)
                await eventually("busy") { r.actions.othersCard?.busy != nil }
                if how == "clock" { r.long.go() } else { r.others?.giveUp() }
            }
            await r.ends()
            XCTAssertTrue(r.actions.othersCard == nil, how)
            XCTAssertEqual(r.notes, [], how)
            await eventually("withdrawn") { r.wire.times("withdraw") == 1 }
            r.ask([16])
            r.actions.answer(true)
            await r.ends()
            XCTAssertEqual(r.wire.times("perform"), 1, "the place is free: \(how)")
        }
    }

    func testTwoWindows() async {
        let first = Rig(rows, roots: [16, 17]), client = first.wire.client()
        let one = Rig(rows, roots: [16, 17], wire: first.wire, client: client), two = Rig(rows, roots: [16, 17], wire: first.wire, client: client)
        await one.begin([16], holding: "approve")
        two.ask([17])
        two.actions.answer(true)
        await two.ends()
        XCTAssertEqual(two.notes, ["\(Self.named("guestd", 17)): Another question is open, or three were declined in a row. Nothing was done. Try again in a minute."])
        XCTAssertTrue(one.actions.othersCard != nil, "the first goes on")
        one.wire.answer("approve")
        await one.ends()
        XCTAssertEqual(one.wire.sent.filter { $0.hasPrefix("add") }, ["add 7 16 1016 1"])
    }

    func testWhatWaitsComesAfterTheRun() async {
        let r = Rig(rows, roots: [16])
        await r.begin([16], holding: "approve")
        r.actions.trying = [(.end, [r.id(15)])]
        r.actions.goOn()
        XCTAssertTrue(r.actions.question == nil)
        r.wire.answer("approve")
        await r.ends()
        XCTAssertEqual(r.actions.question?.title, "End other (15)?")
    }

    // MARK: who, and what it reads

    func testOnlyTheWindowsGetIt() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var made: Set<String> = [], lent: [String] = []
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            if text.contains(/ProcessOthersEnd\(/) { made.insert(file) }
            lent += text.matches(of: /lendOthers\(/).map { _ in file }
        }
        let windows = "ProsperApp/ProcessWindow/"
        XCTAssertEqual(made, [windows + "ProcessDetailWindow.swift"])
        XCTAssertEqual(lent.sorted(), [windows + "ProcessDetailWindow.swift", windows + "ProcessDetailWindow.swift", windows + "ProcessInspectorWindow.swift"])
        let own = try String(contentsOf: dir.appendingPathComponent(windows + "ProcessOthersEnd.swift"), encoding: .utf8)
        XCTAssertFalse(own.contains(/Logger|log\(|print\(|NSLog|signpost/), "nothing of it is logged")
        XCTAssertEqual(own.matches(of: /HelperActRun\(/).count, 1)
    }

    func testWhenAProgramStarted() throws {
        XCTAssertEqual(ProcessHelperProgram.started(getpid()), KillProcessSupport.startTime(getpid()))
        XCTAssertTrue(ProcessHelperProgram.started(1) != nil, "macOS tells it of root's programs")
        XCTAssertTrue(ProcessHelperProgram.started(.max) == nil)
        var pid: pid_t = 0, info = siginfo_t()
        var words: [UnsafeMutablePointer<CChar>?] = [strdup("true"), nil]
        defer { free(words[0]) }
        XCTAssertEqual(posix_spawn(&pid, "/usr/bin/true", nil, nil, &words, nil), 0)
        XCTAssertEqual(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT), 0)
        XCTAssertTrue(ProcessHelperProgram.started(pid) == nil, "it has ended and waits for its parent")
        XCTAssertEqual(waitpid(pid, nil, 0), pid)
    }

    // MARK: on screen (never ordered in)

    private func window(_ r: Rig, size: NSSize = NSSize(width: 560, height: 360)) -> NSWindow {
        _ = ThemeStore.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            Spacer(minLength: 0)
            ProcessEndResults(actions: r.actions)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(SettingsBackground()).overlay { ProcessQuestionLayer(actions: r.actions) }
            .environment(\._accessibilityReduceMotion, true))
        return window
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    private func shade(_ window: NSWindow) -> QuestionKeysView? {
        func find(_ view: NSView) -> QuestionKeysView? { view as? QuestionKeysView ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
    }

    func testTheKeysOfTheCard() async throws {
        let r = Rig(rows, roots: [16]), window = window(r)
        r.wire.next("approve", .say(.busy))
        r.ask([16])
        r.actions.answer(true)
        await eventually("busy") { r.actions.othersCard?.busy != nil }
        await settle(window)
        XCTAssertEqual(shade(window)?.accessibilityLabel(), r.actions.othersCard?.spoken)
        r.wire.next("approve", .hold)
        shade(window)?.turn?()
        await settle(window)
        shade(window)?.press?()
        await eventually("asked again") { r.wire.times("approve") == 2 }
        await settle(window)
        shade(window)?.turn?()          // there is only Cancel
        await settle(window)
        shade(window)?.press?()
        XCTAssertTrue(r.actions.othersCard == nil)
        r.wire.answer("approve")
        await r.ends()
        XCTAssertEqual(r.wire.times("perform"), 0)
    }

    /// The smallest window, eight of each: every line of the card has room, and the card stands in the window.
    func testTheCardFitsTheSmallestWindow() async throws {
        let long = (0..<10).map { fakeProcess(Int32(60_020 + $0), name: "com.example.a-service-with-a-long-name-\($0)") }, own = (0..<8).map { fakeProcess(Int32(40 + $0), name: "own\($0)") }
        let r = Rig(long + own, roots: Set(60_020..<60_030))
        r.ask(.forceEnd, (own + long).map(\.id.pid))
        let question = try XCTUnwrap(r.actions.question)
        for asked in [question, OthersCard(names: question.othersNames), OthersCard(names: question.othersNames, busy: "Another question is open.")] as [any ProcessAsking] {
            let size = NSHostingView(rootView: ProcessQuestionCard(question: asked) { _ in }).fittingSize
            XCTAssertLessThanOrEqual(size.width, 560)
            XCTAssertGreaterThan(size.height, 100)
        }
        // A line that is too long for the smallest window would be cut after six.
        let text = NSAttributedString(string: "8 programs of macOS or another user: com.example.a-service-with-a-long-na… (60021): Prosper leaves it alone: it belongs to macOS or protects "
            + "this Mac, or a running agent session needs it. Nothing was done. Try again without it.", attributes: [.font: NSFont.systemFont(ofSize: sz(12))])
        let lines = text.boundingRect(with: NSSize(width: sz(320), height: 1_000), options: .usesLineFragmentOrigin).height / NSAttributedString(string: "x", attributes: [.font: NSFont.systemFont(ofSize: sz(12))]).size().height
        XCTAssertLessThanOrEqual(lines.rounded(), 6)
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let many = rows + (0..<10).map { fakeProcess(Int32(60_020 + $0), name: "com.example.a-service-\($0)") }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func take(_ name: String, _ prepare: (Rig) async -> Void) async throws {
                let r = Rig(many, roots: Set(60_020..<60_030).union([16, 17])), window = window(r)
                window.contentView?.appearance = NSApp?.appearance
                await prepare(r)
                await settle(window)
                try ProcessToolbarTests.picture(try XCTUnwrap(window.contentView), to: dir.appendingPathComponent("\(isDark ? "dark" : "light")-\(name).png"))
                r.actions.stop()
            }
            try await take("mixed") { $0.ask(.forceEnd, [13, 15, 16, 17]) }
            try await take("many") { $0.ask([13] + Array(60_020..<60_030)) }
            try await take("raise") { $0.fake.nices[13] = 20; $0.ask(.lower(0), [13]) }
            try await take("priority-mixed") { $0.fake.nices[13] = 20; $0.fake.nices[16] = 20; $0.ask(.lower(10), [13, 15, 16, 17]) }
            try await take("waiting") { await $0.begin([16, 17], holding: "approve") }
            try await take("busy") { r in
                r.wire.next("approve", .say(.busy))
                r.ask([16, 17])
                r.actions.answer(true)
                await eventually("busy") { r.actions.othersCard?.busy != nil }
            }
            try await take("without") { r in
                r.wire.next("add", .say(.protectedProgram))
                r.ask([16, 17])
                r.actions.answer(true)
                await r.ends()
            }
        }
    }
}
