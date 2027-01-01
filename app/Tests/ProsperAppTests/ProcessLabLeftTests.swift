import Foundation
import os
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import StatsCore
import XCTest

/// #3690: Prosper takes away what a crash of the memory tool left, and no address of a saved start gets into a text. Every folder is the test's own.
final class ProcessLabLeftTests: XCTestCase {
    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
    private static func source(_ file: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8) }
    private static func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// The two folders with a file of a crash in each.
    private func crashed(_ folder: URL) throws -> [URL] {
        try ["maps", "paths"].map { name in
            let room = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: PointerMapRoom(folder: room).newFile())
            return room
        }
    }

    /// The path only; nothing looks into it. On a Mac whose TMPDIR is another folder the first line alone tells the two functions apart.
    func testProsperAndTheToolHaveTheSameFolder() throws {
        let tool = try XCTUnwrap(LabProgram.from([], noCoreFile: { true }, person: nil)).settings.folder
        XCTAssertEqual(ProcessLabLeft.live.folder(), tool)
        XCTAssertEqual(ProcessLabLeft.live.folder().lastPathComponent, "eu.illegible.prosper.memory-tool")
        for file in ["ProcessLab/ProcessLabTool.swift", "../ProcessMemoryToolAppSide/MemoryToolStart.swift"] {
            let code = try Self.source(file).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            XCTAssertFalse(code.contains { $0.contains("NSTemporaryDirectory") || $0.contains("temporaryDirectory") }, file)
        }
    }

    /// Process Lab is off here: nothing of it is made or asked.
    @MainActor func testAnOldFileGoesAtTheStartOfProsper() async throws {
        let folder = tempDir(), rooms = try crashed(folder), onMain = OSAllocatedUnfairLock(initialState: [Bool]())
        let left = ProcessLabLeft(folder: { folder }, now: {
            onMain.withLock { $0.append(pthread_main_np() != 0) }
            return Date(timeIntervalSinceNow: 120)
        }, pause: { _ in XCTFail("nothing waits at the start") })
        await left.atStart().value
        for room in rooms { XCTAssertEqual(Self.names(room), [], room.lastPathComponent) }
        XCTAssertEqual(onMain.withLock { $0 }, [false], "never on the main thread")
    }

    func testAYoungFileStaysAndGoesAtTheLaterSweep() async throws {
        let folder = tempDir(), rooms = try crashed(folder), ahead = OSAllocatedUnfairLock(initialState: 0.0), waits = OSAllocatedUnfairLock(initialState: [Double]())
        let left = ProcessLabLeft(folder: { folder }, now: { Date(timeIntervalSinceNow: ahead.withLock { $0 }) }, pause: { seconds in
            waits.withLock { $0.append(seconds) }
            ahead.withLock { $0 += seconds }
        })
        await left.atStart().value
        for room in rooms { XCTAssertEqual(Self.names(room).count, 1, "a minute has to pass") }
        // Twice at once: two tools may end together.
        let (first, second) = (left.later(), left.later())
        await first.value
        await second.value
        for room in rooms { XCTAssertEqual(Self.names(room), [], room.lastPathComponent) }
        XCTAssertEqual(waits.withLock { $0 }, [70, 70])
        XCTAssertGreaterThan(ProcessLabLeft.wait, 60)
    }

    func testAHeldFileALinkAndAForeignNameStay() async throws {
        let folder = tempDir(), rooms = try crashed(folder), aim = folder.appendingPathComponent("aim")
        try Data("x".utf8).write(to: aim)
        var held: [Int32] = [], wanted: [[String]] = []
        defer { for file in held { close(file) } }
        for room in rooms {
            let old = try XCTUnwrap(Self.names(room).first), one = PointerMapRoom(folder: room), busy = one.newFile(), link = one.newFile()
            let file = open(busy.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            XCTAssertGreaterThanOrEqual(file, 0)
            held.append(file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: aim)
            for name in ["other", "passing-", "passing-1", "x" + old] { try Data("x".utf8).write(to: room.appendingPathComponent(name)) }
            wanted.append(Self.names(room).filter { $0 != old })
        }
        await ProcessLabLeft(folder: { folder }, now: { Date(timeIntervalSinceNow: 120) }).atStart().value
        XCTAssertEqual(rooms.map(Self.names), wanted, "only the one of the crash goes")
        XCTAssertEqual(wanted.map(\.count), [6, 6])
        XCTAssertTrue(FileManager.default.fileExists(atPath: aim.path))
    }

    func testWithoutTheFolderNothingIsMade() async {
        let none = tempDir().appendingPathComponent("none")
        await ProcessLabLeft(folder: { none }).atStart().value
        XCTAssertFalse(FileManager.default.fileExists(atPath: none.path))
    }

    /// Each kind of tool, and also one that never came to run: there is no such program.
    @MainActor func testEachEndOfAToolAsksForTheLaterSweep() async throws {
        let chosen = LabSessionRig.program(7), clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })
        for isLab in [true, false] {
            let ended = expectation(description: "left"), count = OSAllocatedUnfairLock(initialState: 0)
            let calls = ProcessLabToolCalls(numbers: { _ in .init(unique: 9, version: 3) }, start: { _ in chosen.id.startedMicroseconds }, path: { _ in chosen.path }, session: { _ in .none },
                                            left: {
                                                count.withLock { $0 += 1 }
                                                ended.fulfill()
                                            })
            let turns = ProcessLabTurns(), program = "/opt/example/none"
            var made: [AnyObject] = []
            if isLab {
                let tool = try XCTUnwrap(ProcessLabToolCalls.maker(calls, clock: clock, turns: turns, program: program)(chosen) { _ in })
                made.append(tool)
                tool.start()
            } else {
                let access = try XCTUnwrap(ProcessLabToolCalls.reader(calls, clock: clock, turns: turns, program: program)(chosen, { _ in }, {}))
                made.append(access.reading)
                access.start()
            }
            await fulfillment(of: [ended], timeout: 120)
            XCTAssertEqual(count.withLock { $0 }, 1)
            withExtendedLifetime(made) {}
        }
    }

    /// What no row may run, because it is about the real folder: where Prosper asks for the two sweeps.
    func testProsperAsksForBothWhateverTheSwitchSays() throws {
        let app = try Self.source("AppDelegate.swift"), tool = try Self.source("ProcessLab/ProcessLabTool.swift")
        // A line of its own in the start, beside the switch and behind no condition.
        XCTAssertTrue(app.contains("\n        ProcessLabGate.shared.isOn = processLabExtLive   // #3210: opt-in too\n        ProcessLabLeft.live.atStart()"))
        XCTAssertEqual(app.components(separatedBy: "ProcessLabLeft").count, 2)
        XCTAssertTrue(tool.contains("static let live = ProcessLabToolCalls(left: { ProcessLabLeft.live.later() })"))
        XCTAssertEqual(tool.components(separatedBy: "_ calls: ProcessLabToolCalls = .live,").count, 3, "the lab and the Inspector")
    }

    // MARK: no address in a text

    private final class File: MemoryStartFile { let size: UInt64 = 4_711 }

    @MainActor func testNoAddressOfASavedStartGetsIntoAText() throws {
        let folder = Self.sources.appendingPathComponent("ProcessLab")
        let files = Self.names(folder).filter { $0.hasPrefix("ProcessLabStarts") } + ["ProcessLabPaths.swift"]
        XCTAssertGreaterThanOrEqual(files.count, 3)
        for file in files {
            let text = try Self.source("ProcessLab/" + file)
            for word in ["print(", "NSLog", "Logger", "os_log", "dump(", "fatalError("] { XCTAssertFalse(text.contains(word), "\(file): \(word)") }
        }
        let run = ProcessIdentity(pid: 101, startSeconds: 10, startMicroseconds: 5)
        let start = ProcessLabStarts.Start(run: run, at: Date(timeIntervalSince1970: 100), address: 0x1_0000_4711, file: File(), typed: "0x100004711", inApple: false)
        let saved = ProcessLabStarts.Saved(time: "10:11", address: "0x100004711", spoken: "Saved at 10:11, 0x100004711")
        let line = ProcessLabStarts.Line(state: .ready, sentence: "1 start", buttons: [], starts: [saved], note: "0x100004711")
        XCTAssertTrue(line.hint.contains("0x100004711"), "control: on the screen it stands")
        let way = try XCTUnwrap(ProcessLabPath(MemoryPath(library: 0, distance: 0x4711, offsets: [8, 16], now: .at(0x1_0000_4711, [1, 2])), [MemoryPathsLibrary(name: "lib4711", isProgram: false)]))
        for (thing, name) in [(start, "Start"), (saved, "Saved"), (line, "Line"), (way, "ProcessLabPath")] as [(Any, String)] {
            var dumped = ""
            dump(thing, to: &dumped)
            for text in ["\(thing)", String(reflecting: thing), dumped, "\([thing])"] {
                XCTAssertTrue(text.contains(name), name)
                XCTAssertFalse(text.contains { $0.isNumber }, name)
            }
        }
    }
}
