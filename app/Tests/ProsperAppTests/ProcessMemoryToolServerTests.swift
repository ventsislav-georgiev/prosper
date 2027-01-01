import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import ProtectedPrograms
import XCTest

/// #3053: who may open what, in what order, and what ends it. Made-up programs, and the practice program's own port.
final class ProcessMemoryToolServerTests: XCTestCase {

    // MARK: refusals

    func testEveryRefusalComesBeforeTheQuestion() throws {
        func changed(_ change: (inout LabFacts) -> Void) -> LabFacts { var f = LabToolRig.facts; change(&f); return f }
        func target(_ pid: pid_t) -> LabTarget { LabTarget(pid: pid, unique: 99, version: 7, path: LabToolRig.target.path) }
        let other = getuid() + 1
        let rows: [(String, LabTarget, LabFacts?, LabFailure)] = [
            ("the kernel", target(0), LabToolRig.facts, .system),
            ("launchd", target(1), LabToolRig.facts, .system),
            ("no number at all", target(-5), LabToolRig.facts, .system),
            ("itself", target(getpid()), LabToolRig.facts, .itself),
            ("its parent", target(getppid()), LabToolRig.facts, .parent),
            ("not there", LabToolRig.target, nil, .gone),
            ("the number is another's", LabToolRig.target, changed { $0.unique = 100 }, .anotherProgram),
            ("an exec", LabToolRig.target, changed { $0.version = 8 }, .anotherProgram),
            ("another path", LabToolRig.target, changed { $0.path = "/Users/example/other" }, .anotherProgram),
            ("no path", LabToolRig.target, changed { $0.path = nil }, .anotherProgram),
            ("another user", LabToolRig.target, changed { $0.users[0] = other }, .otherUser),
            ("started by another user", LabToolRig.target, changed { $0.users[1] = other }, .otherUser),
            ("can turn into another user", LabToolRig.target, changed { $0.users[2] = 0 }, .otherUser),
            ("Apple's", LabToolRig.target, changed { $0.flags = 0x0400_0000 }, .apple),
            ("hardened", LabToolRig.target, changed { $0.flags = 0x0001_0000 }, .hardened),
            ("Apple's that can be debugged", LabToolRig.target, changed { $0.flags = 0x0401_0004 }, .apple),
            ("no flags told", LabToolRig.target, changed { $0.flags = nil }, .unreadable),
        ]
        for (what, target, facts, want) in rows {
            var system = LabToolRig.system()
            system.look = { _ in facts }
            let asker = LabToolRig.Asker(.read), rig = try LabToolRig(system, asker: asker, folder: tempDir())
            try rig.open(target, reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(want), what)
            XCTAssertEqual(rig.ended(), .done, what)
            XCTAssertEqual([asker.asked.value.count, rig.ports.value], [0, 0], what)
        }
    }

    /// macOS gives the port of a hardened build that can be debugged, so it gets its question like any other.
    func testAHardenedProgramThatCanBeDebuggedIsNotRefused() {
        for (flags, want) in [(UInt32(0x0001_0004), nil), (0x0001_0000, .hardened), (0x0400_0004, .apple)] as [(UInt32, LabFailure?)] {
            var facts = LabToolRig.facts
            facts.flags = flags
            let made = facts
            var system = LabToolRig.system()
            system.look = { _ in made }
            XCTAssertEqual(system.refusal(LabToolRig.target), want, String(flags, radix: 16))
        }
    }

    func testAProgramInsideProsperIsProspers() {
        var system = LabToolRig.system()
        XCTAssertEqual(system.refusal(LabToolRig.target), nil)
        system.home = "/Users/example/Games/"
        XCTAssertEqual(system.refusal(LabToolRig.target), .prosper)
        XCTAssertEqual(LabSystem.home(of: "/Applications/Prosper.app/Contents/MacOS/ProsperMemoryTool"), "/Applications/Prosper.app/")
        XCTAssertTrue(LabSystem.home(of: "/Users/example/build/ProsperMemoryTool") == nil)
    }

    func testTheTableOfProtectedProgramsIsAskedAndItsNoCounts() throws {
        let rows: [(ProgramVerdict, LabFailure)] = [
            (.never(.listed(.prosper)), .prosper), (.never(.listed(.system)), .apple), (.never(.listed(.security)), .protected),
            (.never(.liveSession), .protected), (.never(.changedCopy), .protected), (.never(.otherUser), .otherUser),
            (.never(.unreadable), .unreadable), (.never(.tookTooLong), .unreadable),
        ]
        for (verdict, want) in rows {
            XCTAssertEqual(LabSystem.verdict(verdict, maker: nil), .never(want))
            var system = LabToolRig.system()
            system.judge = { _, _ in LabSystem.verdict(verdict, maker: nil) }
            let asker = LabToolRig.Asker(.read), rig = try LabToolRig(system, asker: asker, folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(want))
            XCTAssertEqual([asker.asked.value.count, rig.ports.value], [0, 0])
        }
        XCTAssertEqual(LabSystem.verdict(.ask(lines: [.noMaker], ownBuildBox: true), maker: "T"), .ask(maker: "T", lines: [.noMaker], ownBuildBox: true))
    }

    /// The real looks, at a program of Apple's this test started itself, and at the practice program.
    func testTheRealLooksKnowApplesProgramAndThePracticeProgram() async throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["60"]
        try sleep.run()
        defer { sleep.terminate() }
        let system = LabSystem(readPort: { _ in (KERN_FAILURE, 0) })
        func target(_ pid: pid_t) throws -> LabTarget {
            let facts = try XCTUnwrap(system.look(pid))
            return LabTarget(pid: pid, unique: facts.unique, version: facts.version, path: try XCTUnwrap(facts.path))
        }
        XCTAssertEqual(system.refusal(try target(sleep.processIdentifier)), .apple)
        let practice = try MemoryPracticeTests.Practice([])
        defer { practice.kill() }
        XCTAssertEqual(system.refusal(try target(practice.pid)), nil)
        let facts = try XCTUnwrap(system.look(practice.pid))
        let verdict = await system.judge(facts, .none)
        guard case .ask(let maker, let lines, let box) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertTrue(maker == nil && box, "nobody was asked for installed copies, so the box stays")
        XCTAssertEqual(lines.first, .noMaker)
        for session in [LabSession.agent, .master] {
            let verdict = await system.judge(facts, session)
            XCTAssertEqual(verdict, .never(.protected))
        }
        let unknown = await system.judge(facts, .unknown)
        XCTAssertEqual(unknown, .never(.unreadable))
        var old = facts
        old.version &+= 1
        let ended = await system.judge(old, .none)
        XCTAssertEqual(ended, .never(.gone), "the token is of this very start")
    }

    // MARK: the question

    func testWithoutAnAskerOrAfterANoNothingIsOpened() throws {
        for asker in [nil, LabToolRig.Asker(.no)] as [LabToolRig.Asker?] {
            let rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(.no))
            XCTAssertEqual(rig.ended(), .done)
            XCTAssertEqual(rig.ports.value, 0)
        }
    }

    func testTheQuestionIsMadeOfWhatTheToolFoundAndCleanWords() throws {
        let asker = LabToolRig.Asker(.no), rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
        try rig.open(asker: "Claude\n\u{202E}says \u{7}yes", reach: .lab)
        XCTAssertEqual(try rig.next(), .failed(.no))
        XCTAssertEqual(asker.asked.value, [LabQuestion(asker: "Claude says yes", program: "Practice", path: LabToolRig.target.path, maker: "TEAM123456",
                                                       lines: [.runsCommands], ownBuildBox: false, about: LabAbout(target: LabToolRig.target, session: .none), reach: .lab)])
    }

    /// #3392 (sec-1, M8): a yes is for one start of one program and one session.
    func testAYesToAnotherQuestionIsANo() throws {
        let own = LabToolRig.target
        for about in [LabAbout(target: LabTarget(pid: own.pid, unique: own.unique, version: own.version + 1, path: own.path), session: .none),
                      LabAbout(target: LabTarget(pid: own.pid + 1, unique: own.unique, version: own.version, path: own.path), session: .none),
                      LabAbout(target: own, session: .unknown)] {
            let asker = LabToolRig.Asker(.other(about)), rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(.no))
            XCTAssertEqual(rig.ended(), .done)
            XCTAssertEqual([asker.asked.value.count, rig.ports.value], [1, 0], "\(about)")
        }
    }

    /// The person is not left with a question about nothing.
    func testTheQuestionIsTakenBackWhenTheProgramEnds() throws {
        let ends = Shared<(@Sendable () -> Void)?>(nil)
        var system = LabToolRig.system()
        system.watch = { _, end in ends.value = end; return LabWatch(nil) }
        let asker = LabToolRig.Asker(nil), rig = try LabToolRig(system, asker: asker, folder: tempDir())
        try rig.open(reach: .lab)
        XCTAssertTrue(rig.waitFor { asker.asked.value.count == 1 })
        XCTAssertEqual(asker.withdrawn.value, 0)
        ends.value?()
        XCTAssertEqual(try rig.next(), .failed(.targetEnded))
        XCTAssertEqual(asker.withdrawn.value, 1)
        XCTAssertEqual(rig.ports.value, 0)
    }

    func testTheMakersNameIsCleanedLikeTheOthers() throws {
        for (maker, want) in [("Team\n\u{202E}A", "Team A"), (String(repeating: "x", count: 500), String(repeating: "x", count: 63) + "…")] {
            var system = LabToolRig.system()
            system.judge = { _, _ in .ask(maker: maker, lines: [], ownBuildBox: false) }
            let asker = LabToolRig.Asker(.no), rig = try LabToolRig(system, asker: asker, folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(.no))
            XCTAssertEqual(asker.asked.value.map(\.maker), [want])
        }
    }

    func testTextIsOneLineAndNotLongerThanAsked() {
        XCTAssertEqual(LabText.clean("  a\t\tb\u{2028}c ", most: 64), "a b c")
        XCTAssertEqual(LabText.clean(String(repeating: "x", count: 65), most: 64), String(repeating: "x", count: 63) + "…")
        XCTAssertEqual(LabText.clean(String(repeating: "x", count: 64), most: 64).count, 64)
        XCTAssertEqual(LabText.clean("e\u{301}", most: 64), "é")
        XCTAssertLessThan(LabText.clean("e" + String(repeating: "\u{301}", count: 500), most: 64).unicodeScalars.count, 4)
        XCTAssertEqual(LabText.clean("\u{200B}\u{E000}", most: 64), "")
    }

    // MARK: between the yes and the port

    func testAnotherStartOfTheNumberBetweenQuestionAndPortIsRefused() throws {
        let now = Shared(LabToolRig.facts)
        var system = LabToolRig.system()
        system.look = { _ in now.value }
        let asker = LabToolRig.Asker(.read) { now.change { $0.unique += 1; $0.version += 1 } }
        let rig = try LabToolRig(system, asker: asker, folder: tempDir())
        try rig.open(reach: .lab)
        XCTAssertEqual(try rig.next(), .failed(.anotherProgram))
        XCTAssertEqual(rig.ports.value, 0, "macOS was not asked")
    }

    /// Everything before the port says yes; the port in hand is of another start (sec-1, M4).
    func testThePortInHandIsComparedAndGivenBack() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        let port = try practice.readPort(), before = PracticeRig.rights(port)
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version &+ 1)
        let made = facts
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in made }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir())
        try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
        XCTAssertEqual(try rig.next(), .failed(.anotherProgram))
        XCTAssertEqual(PracticeRig.rights(port), before - 1)
    }

    func testAnExecOrAnEndAfterTheYesIsTheEnd() throws {
        let practice = try PracticeRig(), port = try practice.readPort()
        defer { practice.end() }
        for isOpen in [true, false] {
            let ends = Shared<(@Sendable () -> Void)?>(nil), wait = DispatchSemaphore(value: 0)
            var facts = LabToolRig.facts
            (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
            let made = facts
            if isOpen { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1) }
            var system = LabToolRig.system { _ in
                if isOpen { return (KERN_SUCCESS, port) }
                wait.wait()
                return (KERN_FAILURE, 0)
            }
            system.look = { _ in made }
            system.watch = { _, end in ends.value = end; return LabWatch(nil) }
            let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir())
            try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
            if isOpen {
                guard case .opened = try rig.next() else { return XCTFail("not opened") }
            } else {
                XCTAssertTrue(rig.waitFor { rig.ports.value == 1 })
            }
            ends.value?()
            XCTAssertEqual(try rig.next(), .failed(.targetEnded))
            XCTAssertEqual(rig.ended(), .done)
            wait.signal()
        }
        mach_port_deallocate(mach_task_self_, port)
    }

    /// The real watch, on the practice program.
    func testTheRealWatchTellsOfTheEnd() throws {
        let practice = try MemoryPracticeTests.Practice([]), ended = expectation(description: "the end")
        defer { practice.kill() }
        ended.assertForOverFulfill = false
        let watch = LabSystem.systemWatch(practice.pid) { ended.fulfill() }
        practice.kill()
        wait(for: [ended], timeout: 60)
        withExtendedLifetime(watch) {}
    }

    func testWhatMacOSDeclinesIsNotTriedAgain() throws {
        for (stays, want) in [(true, LabFailure.notAllowed), (false, .targetEnded)] {
            let isThere = Shared(true)
            var system = LabToolRig.system { _ in
                isThere.value = stays
                return (KERN_FAILURE, 0)
            }
            system.look = { _ in isThere.value ? LabToolRig.facts : nil }
            let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertEqual(try rig.next(), .failed(want))
            XCTAssertEqual(rig.ended(), .done)
            XCTAssertEqual(rig.ports.value, 1)
        }
    }

    /// macOS asks the person; meanwhile Cancel and close work, and a port that comes late is given back.
    func testCancelAndStopWorkWhileThePortCallWaits() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        for (said, want) in [(LabMessage.cancel(), LabMessage.failed(.cancelled)), (.stop, .stopped)] {
            let port = try practice.readPort(), before = PracticeRig.rights(port), wait = DispatchSemaphore(value: 0)
            let rig = try LabToolRig(LabToolRig.system { _ in
                wait.wait()
                return (KERN_SUCCESS, port)
            }, asker: LabToolRig.Asker(.read), folder: tempDir())
            try rig.open(reach: .lab)
            XCTAssertTrue(rig.waitFor { rig.ports.value == 1 })
            rig.say(said)
            XCTAssertEqual(try rig.next(), want)
            XCTAssertEqual(rig.ended(), .done)
            wait.signal()
            XCTAssertTrue(rig.waitFor { PracticeRig.rights(port) == before - 1 }, "a port nobody waits for any more")
        }
    }

    func testCancelWhileTheQuestionStandsIsTheEnd() throws {
        let asker = LabToolRig.Asker(nil), rig = try LabToolRig(LabToolRig.system(), asker: asker, folder: tempDir())
        try rig.open(reach: .lab)
        XCTAssertTrue(rig.waitFor { asker.asked.value.count == 1 })
        rig.say(.cancel())
        XCTAssertEqual(try rig.next(), .failed(.cancelled))
        XCTAssertEqual([rig.ports.value, asker.withdrawn.value], [0, 1])
    }

    // MARK: how far a scan is

    /// Quick scans one after the other, then long ones over the shared libraries, which are only read. Five words need four
    /// times the limit at least; a slow Mac only makes it longer.
    func testManyQuickScansLeaveOneTellerOfProgress() throws {
        let practice = try PracticeRig(), port = try practice.readPort(), limit = 0.1
        defer { practice.end() }
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let made = facts
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in made }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir(), progress: limit)
        try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened = try rig.next() else { return XCTFail("not opened") }
        var number: UInt32 = 0, words = 0
        /// Until the scan is over, or five words came.
        func scan(_ call: LabCall, until most: Int = .max) throws {
            number += 1
            rig.say(.call(number, call))
            XCTAssertEqual(try rig.next(), .reply(number, .started))
            while words < most {
                guard case .news(let news)? = try rig.next() else { return XCTFail("no news") }
                guard case .progress = news else { return }
                words += 1
            }
        }
        let rule = LabRule(.exact, .int32, first: "111111", locale: "en_US")
        try scan(.scanStart(rule, step: 0, RegionFilter()))
        for _ in 0..<40 { try scan(.scanNext(rule)) }
        let all = RegionFilter.all
        words = 0
        let start = ContinuousClock.now
        while words < 5, start.duration(to: .now) < .seconds(60) {
            try scan(.scanStart(LabRule(.exact, .int64, first: "81985529216486895", locale: "en_US"), step: 1, all), until: 5)
        }
        XCTAssertEqual(words, 5)
        XCTAssertGreaterThan(start.duration(to: .now), .seconds(4 * limit * 0.9))
    }

    /// #3483: what each run says, and that an earlier search made room, is not its end: the tool goes on telling how far it is.
    func testARepeatedSearchRunsUntilItsEnd() throws {
        let practice = try PracticeRig(), port = try practice.readPort()
        defer { practice.end() }
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let made = facts, isFull = Shared(false)
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in made }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir(), progress: 0.01, settings: {
            // Full for one question, so that the oldest search makes room.
            $0.freeSpace = { isFull.change { defer { $0 = false }; return $0 } ? 0 : 1 << 50 }
            ($0.repeatPause, $0.repeatRate) = (0.05, 1e12)
        })
        try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened = try rig.next() else { return XCTFail("not opened") }
        /// The next news that is no progress, and whether there was progress before it.
        func news() throws -> (LabNews?, hasProgress: Bool) {
            var hasProgress = false
            while case .news(let news)? = try rig.next() {
                guard case .progress = news else { return (news, hasProgress) }
                hasProgress = true
            }
            return (nil, hasProgress)
        }
        let same = LabRule(.same, .int32, locale: "en_US")
        for (number, call) in [(1, .scanStart(LabRule(.unknown, .int32, locale: "en_US"), step: 0, RegionFilter())), (2, .scanNext(same))] as [(UInt32, LabCall)] {
            rig.say(.call(number, call))
            XCTAssertEqual(try rig.next(), .reply(number, .started))
            guard case .scanDone? = try news().0 else { return XCTFail("no end") }
        }
        rig.say(.call(3, .scanNext(same, repeats: true)))
        XCTAssertEqual(try rig.next(), .reply(3, .started))
        var runs = 0, hasForgotten = false, goesOn = false
        while !goesOn, runs < 100 {
            let (news, hasProgress) = try news()
            goesOn = hasForgotten && hasProgress
            switch news {
            case .repeated?:
                runs += 1
                if runs == 1 { isFull.value = true }
            case .forgot(let numbers, _)?:
                XCTAssertEqual(numbers, [1])
                hasForgotten = true
            default: return XCTFail("it ended: \(String(describing: news))")
            }
        }
        XCTAssertTrue(hasForgotten)
        XCTAssertTrue(goesOn, "no progress after \(runs) runs")
        rig.say(.cancel())
        var last = try news().0
        while case .repeated? = last { last = try news().0 }
        guard case .scanDone? = last else { return XCTFail("no end: \(String(describing: last))") }
        for number in 4..<14 as Range<UInt32> {
            usleep(10_000)
            rig.say(.call(number, .results(from: 0, count: 1)))
            guard case .reply(number, _)? = try rig.next() else { return XCTFail("it is still told how far a search is that has ended") }
        }
    }

    // MARK: who talks

    func testWhoIsNotProvenHearsNothing() throws {
        let open = LabWire.frame(.open(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab)))
        let rows: [(String, [UInt8], (inout StagePeer) -> Void, StageExit)] = [
            ("bytes in the pipe before the proof", open, { _ in }, .foreign),
            ("another process", [], { $0.pid = { getppid() } }, .foreign),
            ("the signature", [], { $0.skipsSignature = false; $0.team = { "TEAM123456" }; $0.signed = { _, _, _ in false } }, .foreign),
            ("the parent changed since the start", [], { $0.starter = { Data(count: 40) } }, .foreign),
            ("before macOS 15.4", [], { $0.starter = { Data(count: 56) } }, .oldMacOS),
        ]
        for (what, first, change, want) in rows {
            let rig = try LabToolRig(LabToolRig.system(), asker: LabToolRig.Asker(.read), folder: tempDir(), open: 1, first: first, peer: change)
            XCTAssertEqual(rig.ended(), want, what)
            XCTAssertTrue(try rig.next() == nil, what)
        }
    }

    func testAnotherTokenLaterIsForeign() throws {
        let isLater = Shared(false)
        let rig = try LabToolRig(LabToolRig.system(), asker: LabToolRig.Asker(.read), folder: tempDir()) {
            let real = $0.token
            $0.token = { pipe in
                guard isLater.value, var token = real(pipe) else { return real(pipe) }
                token[28] ^= 1   // the version: an exec
                return token
            }
        }
        XCTAssertEqual(try rig.next(), .ask)
        isLater.value = true
        rig.say(.open(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab)))
        XCTAssertEqual(rig.ended(), .foreign)
        XCTAssertEqual(rig.ports.value, 0)
    }

    func testAnythingButTheAgreedWordsIsTheEnd() throws {
        let open = LabMessage.open(LabOpen(target: LabToolRig.target, asker: "", session: .none, reach: .lab))
        let rows: [(String, [LabMessage], StageExit)] = [
            ("a call before open", [.call(1, .scanUndo())], .broken), ("the tool's own word", [.stopped], .broken),
            ("a second open", [open, open], .broken), ("stop at once", [.stop], .done),
        ]
        for (what, words, want) in rows {
            let rig = try LabToolRig(LabToolRig.system(), asker: LabToolRig.Asker(nil), folder: tempDir())
            XCTAssertEqual(try rig.next(), .ask)
            rig.say(raw: words.flatMap(LabWire.frame))
            XCTAssertEqual(rig.ended(), want, what)
        }
        let silent = try LabToolRig(LabToolRig.system(), asker: nil, folder: tempDir(), open: 0.05)
        XCTAssertEqual(silent.ended(), .broken, "nothing at all")
        let gone = try LabToolRig(LabToolRig.system(), asker: LabToolRig.Asker(nil), folder: tempDir())
        XCTAssertEqual(try gone.next(), .ask)
        gone.close()
        XCTAssertEqual(gone.ended(), .done, "the pipe's end")
    }

    // MARK: arguments

    func testTheProgramTakesNoTargetAndHasNoAskerByItself() throws {
        let shipped = try XCTUnwrap(LabProgram.from([], noCoreFile: { true }, person: nil))
        XCTAssertTrue(shipped.asker == nil)
        let person = LabToolRig.Asker(nil)
        XCTAssertTrue(try XCTUnwrap(LabProgram.from([], noCoreFile: { true }, person: person)).asker as? LabToolRig.Asker === person)
        XCTAssertFalse(shipped.peer.skipsSignature)
        XCTAssertTrue(shipped.peer.starter != nil && shipped.peer.pid() == getppid())
        XCTAssertEqual(shipped.settings.folder.lastPathComponent, "eu.illegible.prosper.memory-tool")
        for words in [["4711"], ["--any-parent"], [LabRealTool.word], [LabRealTool.word, "maybe", "/tmp"], [LabRealTool.word, "yes", "relative"]] {
            XCTAssertTrue(LabProgram.from(words, noCoreFile: { true }, person: person) == nil, "\(words)")
        }
        XCTAssertFalse(try XCTUnwrap(LabProgram.from([LabRealTool.word, "yes", "/tmp"], noCoreFile: { true }, person: person)).peer.skipsSignature)
    }
}
