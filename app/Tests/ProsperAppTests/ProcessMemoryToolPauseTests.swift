import Darwin
import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3451: the tool pauses the practice program, which each row starts itself. While that is paused it answers nothing, so whether it
/// stands still is asked of the kernel (`suspendCount`).
final class ProcessMemoryToolPauseTests: XCTestCase {
    private func goesOn(_ it: ChangeRig, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(it.rig.waitFor { it.practice.suspendCount == 0 }, "goes on: \(what)", file: file, line: line)
    }

    // MARK: who may

    func testWithoutTheRightNothingIsPausedAndNoPortIsAskedFor() throws {
        let it = try ChangeRig(.read, folder: tempDir())
        defer { it.end() }
        XCTAssertEqual(try it.ask(.pause), .refused(.onlyReading), "as a change")
        XCTAssertEqual(try it.ask(.goOn), .paused(false))
        XCTAssertEqual([it.practice.suspendCount, it.rig.controls.value, it.seam.made.value], [0, 0, 0])
    }

    func testTheBrakeListIsAskedByTheTool() throws {
        for name in ["Dock", "WindowServer", "ProsperApp"] {
            let it = try ChangeRig(folder: tempDir(), path: "/opt/example/\(name)")
            defer { it.end() }
            XCTAssertEqual(try it.ask(.pause), .refused(.neverPaused), name)
            XCTAssertEqual([it.practice.suspendCount, it.rig.controls.value], [0, 0], name)
        }
    }

    /// Each program that Prosper is made of is in it, also one that is added later.
    func testTheBrakeListHasTheScreenAndAllOfProsper() throws {
        for path in ["/sbin/launchd", "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow", "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock",
                     "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer", "/Applications/Prosper.app/Contents/MacOS/Prosper"] {
            XCTAssertTrue(LabBrakes.hold(path), path)
        }
        for path in ["/Applications/Shop.app/Contents/MacOS/Shop", "/Users/example/Dock/shop", "/Users/example/Practice.app/Contents/MacOS/ProcessLabPractice", ""] { XCTAssertFalse(LabBrakes.hold(path), path) }
        let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Package.swift"), encoding: .utf8)
        let programs = manifest.matches(of: /\.executableTarget\(\s*name: "(\w+)"/).map { String($0.1) }
        XCTAssertTrue(programs.contains("ProsperMemoryTool"), "the manifest was read")
        XCTAssertEqual(programs.filter { !LabBrakes.hold("/x/" + $0) }.sorted(), ["E2EHost", "MemoryPractice", "MemoryPracticeTool", "ProcessLabPracticeApp"],
                       "only what no person has, and the practice program, in which a person tries Pause")
    }

    // MARK: one at a time

    func testASecondPauseIsTheSameOneAndReadingSearchingAndChangingGoOn() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.ask(.goOn), .paused(false), "nothing was paused")
        for _ in 0..<3 { XCTAssertEqual(try it.ask(.pause), .paused(true)) }
        XCTAssertEqual(it.practice.suspendCount, 1)
        XCTAssertEqual(it.rig.controls.value, 1)
        XCTAssertEqual(try it.ask(.readMany([LabPiece(address: place, count: 4)])), .pieces([littleEndian(Int32(111_111))]))
        XCTAssertEqual(try it.ask(.scanStart(LabRule(.exact, .int32, first: "111111", locale: "en_US"), step: 0, RegionFilter())), .started)
        guard case .scanDone(let hits, _)? = try it.nextNews() else { return XCTFail("no search") }
        XCTAssertGreaterThan(hits.count, 0)
        XCTAssertEqual(try it.ask(it.change(place, 5, over: 111_111)), .changed([.written(old: littleEndian(Int32(111_111)))]))
        XCTAssertEqual(it.practice.suspendCount, 1, "a write gives back only its own hold")
        XCTAssertEqual(try it.ask(.goOn), .paused(false))
        XCTAssertEqual(it.practice.suspendCount, 0, "one is enough for all three")
        XCTAssertEqual(try it.say("i32"), "5")
    }

    func testPausesThatWaitForMacOSAreOneAndAGoOnBehindThemCounts() throws {
        let wait = DispatchSemaphore(value: 0)
        let it = try ChangeRig(folder: tempDir()) { practice in
            wait.wait()
            return (KERN_SUCCESS, practice.controlPort())
        }
        defer { it.end() }
        let calls = [LabCall.pause, .pause, .goOn].map { it.say($0) }
        XCTAssertTrue(it.rig.waitFor { it.rig.controls.value == 1 })
        wait.signal()
        XCTAssertEqual(try calls.map { try it.reply($0) }, [.paused(true), .paused(true), .paused(false)])
        XCTAssertEqual([it.practice.suspendCount, it.rig.controls.value], [0, 1])
    }

    /// The pause does not need the port any more, and nobody has to answer macOS before the program goes on.
    func testItOutlivesThePortAndGoOnWaitsForNobody() throws {
        let wait = DispatchSemaphore(value: 0), asked = Shared(0)
        let it = try ChangeRig(folder: tempDir(), control: { practice in
            if asked.change({ $0 += 1; return $0 }) > 1 { wait.wait() }
            return (KERN_SUCCESS, practice.controlPort())
        }, limits: { $0.idle = 0.02 })
        defer { it.end() }
        let place = try it.practice.address("i32")
        XCTAssertEqual(try it.ask(.pause), .paused(true))
        XCTAssertTrue(it.rig.waitFor { it.seam.dropped.value == 1 }, "the port is back")
        XCTAssertEqual(it.practice.suspendCount, 1)
        let change = it.say(it.change(place, 5, over: 111_111))
        XCTAssertTrue(it.rig.waitFor { it.rig.controls.value == 2 })
        XCTAssertEqual(try it.ask(.pause), .paused(true), "the same one")
        XCTAssertEqual(try it.ask(.goOn), .paused(false))
        XCTAssertEqual(it.practice.suspendCount, 0)
        wait.signal()
        XCTAssertEqual(try it.reply(change), .changed([.written(old: littleEndian(Int32(111_111)))]))
    }

    func testANoOfMacOSPausesNothing() throws {
        let it = try ChangeRig(folder: tempDir()) { _ in (KERN_FAILURE, 0) }
        defer { it.end() }
        XCTAssertEqual(try it.ask(.pause), .refused(.changeNotAllowed))
        XCTAssertEqual(it.practice.suspendCount, 0)
    }

    // MARK: it ends

    func testEachEndLetsTheProgramGoOn() throws {
        let ends: [(String, (ChangeRig) -> Void)] = [("closed in the lab", { $0.rig.say(.stop) }), ("Prosper is gone", { $0.rig.close() }), ("the program's own end", { $0.ends.value?() })]
        for (what, end) in ends {
            let it = try ChangeRig(folder: tempDir())
            defer { it.end() }
            XCTAssertEqual(try it.ask(.pause), .paused(true))
            XCTAssertEqual(it.practice.suspendCount, 1)
            end(it)
            // The rig still has the hand, so this is its own doing and not the end of a process.
            goesOn(it, what)
            it.assertOver(what)
        }
    }

    func testStopChangingLetsItGoOnAndOneThatWaitsIsRefused() throws {
        let it = try ChangeRig(folder: tempDir())
        defer { it.end() }
        XCTAssertEqual(try it.ask(.pause), .paused(true))
        XCTAssertEqual(try it.ask(.takeBack), .takenBack)
        XCTAssertEqual(it.practice.suspendCount, 0, "with the answer")
        XCTAssertEqual(try it.ask(.pause), .refused(.onlyReading))

        let wait = DispatchSemaphore(value: 0), given = Shared(0)
        let late = try ChangeRig(folder: tempDir()) { practice in
            wait.wait()
            defer { given.change { $0 += 1 } }
            return (KERN_SUCCESS, practice.controlPort())
        }
        defer { late.end() }
        let pause = late.say(.pause)
        XCTAssertTrue(late.rig.waitFor { late.rig.controls.value == 1 })
        XCTAssertEqual(try late.ask(.takeBack), .takenBack)
        XCTAssertEqual(try late.reply(pause), .refused(.onlyReading))
        wait.signal()
        XCTAssertTrue(late.rig.waitFor { given.value == 1 })
        XCTAssertEqual(try late.ask(.goOn), .paused(false))
        XCTAssertEqual(late.practice.suspendCount, 0, "the late port pauses nothing")
    }

    /// The writer itself: what the kernel refuses, and a program that became another one a moment before.
    func testAPauseThatFailsHoldsNothing() throws {
        let practice = try PracticeRig()
        defer { practice.end() }
        var calls = practice.calls()
        calls.hold = { _ in (KERN_FAILURE, 0) }
        guard case .refused(KERN_FAILURE) = try practice.writer(calls).pause() else { return XCTFail("not refused") }
        calls = practice.calls()
        let hold = calls.hold, identity = calls.identity, isOther = Shared(false)
        calls.hold = { port in
            isOther.value = true
            return hold(port)
        }
        calls.identity = { isOther.value ? nil : identity($0) }
        guard case .gone = try practice.writer(calls).pause() else { return XCTFail("not gone") }
        XCTAssertEqual([practice.openHolds.count, practice.allHolds.count, practice.suspendCount], [0, 1, 0])
    }

    /// The real tool, killed by the pid of its own start at each step: before a pause, in one and after one. Nobody tidies up then: the
    /// kernel gives the hold back, and the program goes on.
    func testAKilledToolLeavesNoPausedProgram() throws {
        for (step, calls) in [("before", []), ("paused", [LabCall.pause]), ("after", [.pause, .goOn])] {
            let practice = try PracticeRig(), tool = LabRealTool()
            defer { practice.end() }
            let client = try tool.client("change", on: practice, folder: tempDir(), ports: 2)
            client.start()
            try tool.opened()
            for call in calls { XCTAssertEqual(client.answer(call), .success(.paused(call == .pause)), "\(step): \(tool.story)") }
            XCTAssertEqual(practice.suspendCount, step == "paused" ? 1 : 0, step)
            let pid = tool.pid.value
            guard pid > 1, tool.exit.value == nil else { return XCTFail("\(step): no tool of ours") }
            XCTAssertEqual(kill(pid, SIGKILL), 0, step)
            XCTAssertEqual(tool.ended(), 128 + SIGKILL, step)
            let end = Date(timeIntervalSinceNow: 60)
            while practice.suspendCount != 0, Date() < end { usleep(1000) }
            XCTAssertEqual(practice.suspendCount, 0, step)
            XCTAssertEqual(try practice.child.ask("set i32 7"), "ok i32 7", "\(step): it answers again")
        }
    }

    func testThePausedProgramCanEnd() throws {
        let practice = try PracticeRig(), tool = LabRealTool()
        defer { practice.end() }
        let client = try tool.client("change", on: practice, folder: tempDir(), ports: 2)
        client.start()
        try tool.opened()
        XCTAssertEqual(client.answer(.pause), .success(.paused(true)), tool.story)
        practice.child.kill()
        XCTAssertEqual(tool.events.end, .ended(.failed(.targetEnded)), tool.story)
        XCTAssertEqual(tool.ended(), StageExit.done.rawValue)
    }

    // MARK: the wire

    func testAnOlderSideIsRefused() {
        XCTAssertEqual(LabWire.version, 16, "raise it with each change of the wire")
        for old in [UInt8(0), 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] {
            var frame = LabWire.frame(.call(1, .pause)), decoder = LabDecoder(longest: LabWire.longestCall)
            frame[4] = old
            decoder.push(frame)
            XCTAssertThrowsError(try decoder.next(), "\(old)") { XCTAssertEqual($0 as? StageDecoder.Problem, .version, "\(old)") }
        }
    }
}
