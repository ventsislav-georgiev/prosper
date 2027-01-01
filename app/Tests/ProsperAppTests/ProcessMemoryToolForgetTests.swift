import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolCore
import XCTest

/// #3401: "forget" in the tool, in each state of its search. The kernel is made up.
final class ProcessMemoryToolForgetTests: XCTestCase {
    private static let fives = LabRule(.exact, .int32, first: "\(0x0505_0505)", locale: "en_US"), unknown = LabRule(.unknown, .int32, locale: "en_US")
    private static func first(_ rule: LabRule) -> LabCall { .scanStart(rule, step: 0, .usual) }

    /// One page, all bytes 5. A read can be held.
    private final class Rig {
        let folder: URL, settings: ScanSettings, work: LabWork
        private let holds = Shared(false), isHeld = DispatchSemaphore(value: 0), goesOn = DispatchSemaphore(value: 0)
        private let ends = Shared<[LabNews?]>([]), ended = DispatchSemaphore(value: 0)

        init(_ folder: URL) throws {
            self.folder = folder
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: 0x10000, size: 0x4000)
            calls.identity = { _ in one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { [holds, isHeld, goesOn] _, address, buffer in
                guard address >= entry.start, address + UInt64(buffer.count) <= entry.start + entry.size else { return (KERN_INVALID_ADDRESS, 0) }
                if holds.value {
                    holds.value = false
                    isHeld.signal()
                    _ = goesOn.wait(timeout: .now() + 60)
                }
                for index in buffer.indices { buffer[index] = 5 }
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            settings = ScanSettings(folder: folder, workers: 1, freeSpace: { 1 << 50 })
            work = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: settings) { [ends, ended] news in
                ends.change { $0.append(news) }
                ended.signal()
            }
        }

        /// How the scan that runs ended.
        func end() -> LabNews? {
            XCTAssertEqual(ended.wait(timeout: .now() + 60), .success)
            return ends.value.last ?? nil
        }
        func scan(_ call: LabCall, line: UInt = #line) throws {
            XCTAssertEqual(try work.answer(call), .started, line: line)
            guard case .scanDone = end() else { return XCTFail("not done", line: line) }
        }
        /// `body` while the scan stands in its first read.
        func whileHeld(_ call: LabCall, _ body: () throws -> Void) throws {
            holds.value = true
            XCTAssertEqual(try work.answer(call), .started)
            XCTAssertEqual(isHeld.wait(timeout: .now() + 60), .success)
            defer { goesOn.signal() }
            try body()
        }
        func rows() throws -> Int {
            guard case .results(let rows) = try work.answer(.results(from: 0, count: 1000)) else { return -1 }
            return rows.count
        }
        /// Files that take room. They have no name (OldValueFile), so the folder alone would always look empty.
        var files: Int { settings.files.live }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
    }

    private func isEmpty(_ rig: Rig, line: UInt = #line) throws {
        XCTAssertEqual(rig.files, 0, "the disk is free", line: line)
        XCTAssertEqual(try rig.rows(), 0, line: line)
        XCTAssertEqual(try rig.work.answer(.scanUndo()), .refused(.nothingToUndo), line: line)
        XCTAssertEqual(try rig.work.answer(.scanNext(Self.fives)), .refused(.needsEarlierScan), line: line)
    }

    func testNothingHeld() throws {
        let rig = try Rig(tempDir())
        for _ in 0..<2 { XCTAssertEqual(try rig.work.answer(.forget()), .forgotten) }
        // #3600: before the first search there is no set.
        for call in [LabCall.results(from: 0, count: 1000), .scanUndo(), .scanNext(Self.fives)] { XCTAssertEqual(try rig.work.answer(call), .refused(.setGone)) }
        XCTAssertEqual(rig.files, 0)
    }

    func testTheHitsAndTheStepBackGoWithTheirFiles() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(Self.unknown))
        XCTAssertEqual(rig.files, 1)
        XCTAssertEqual(try rig.work.answer(.forget()), .forgotten)
        try isEmpty(rig)
        XCTAssertEqual(try rig.names(), [])

        // The step back is the one with the file.
        try rig.scan(Self.first(Self.unknown))
        try rig.scan(.scanNext(Self.fives))
        XCTAssertGreaterThan(rig.files, 0)
        XCTAssertGreaterThan(try rig.rows(), 0)
        XCTAssertEqual(try rig.work.answer(.forget()), .forgotten)
        try isEmpty(rig)
        XCTAssertEqual(try rig.names(), [])
        try rig.scan(Self.first(Self.fives))
        XCTAssertGreaterThan(try rig.rows(), 0, "a new search as ever")
    }

    /// #3458: another base, by its number, and one that is not kept.
    func testTheToolTakesOnlyABaseItKeeps() throws {
        let rig = try Rig(tempDir()), same = LabRule(.same, .int32, locale: "en_US")
        try rig.scan(Self.first(Self.fives))
        try rig.scan(.scanNext(same, base: 1))
        XCTAssertEqual(try rig.work.answer(.scanNext(same, base: 3)), .refused(.baseGone))
        XCTAssertEqual(try rig.work.answer(.scanNext(same, base: .max)), .refused(.baseGone))
        XCTAssertEqual(try rig.work.answer(.results(from: 0, count: 2, base: 3)), .refused(.baseGone))
        guard case .results(let rows) = try rig.work.answer(.results(from: 0, count: 2, base: 1)) else { return XCTFail("no rows") }
        XCTAssertEqual(rows.map(\.old), [[5, 5, 5, 5], [5, 5, 5, 5]])
        XCTAssertGreaterThan(try rig.rows(), 0, "and the hits are still there")
    }

    func testARepeatedSearchSaysEachRunUntilItIsCancelled() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(Self.fives))
        XCTAssertEqual(try rig.work.answer(.scanNext(Self.fives, repeats: true)), .started)
        guard case .repeated(let hits, _)? = rig.end() else { return XCTFail("no word of the first run") }
        XCTAssertGreaterThan(hits.count, 0)
        rig.work.cancel()
        var end = rig.end()
        while case .repeated? = end { end = rig.end() }
        XCTAssertEqual(end, .scanDone(hits))
        guard case .undone = try rig.work.answer(.scanUndo()) else { return XCTFail("no step back") }
        XCTAssertEqual(try rig.work.answer(.scanUndo()), .refused(.nothingToUndo), "one step for the whole run")
    }

    /// One that comes late: the running search was asked for before it, so its hits are not those meant.
    func testDuringASearchItIsRefusedAndTheNewHitsStay() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(Self.unknown))
        try rig.whileHeld(Self.first(Self.fives)) {
            XCTAssertEqual(try rig.work.answer(.forget()), .refused(.alreadyScanning))
            XCTAssertEqual(rig.files, 1, "nothing has changed")
        }
        guard case .scanDone(let hits, _) = rig.end() else { return XCTFail("the search was ended") }
        XCTAssertGreaterThan(hits.count, 0)
        XCTAssertGreaterThan(try rig.rows(), 0)
    }

    func testAfterACancelledSearchNothingIsLeft() throws {
        let rig = try Rig(tempDir())
        try rig.scan(Self.first(Self.unknown))
        try rig.whileHeld(Self.first(Self.unknown)) { rig.work.cancel() }
        XCTAssertEqual(rig.end(), .scanStopped(.cancelled, limit: 0))
        XCTAssertEqual(rig.files, 1, "the hits before it")
        XCTAssertEqual(try rig.work.answer(.forget()), .forgotten)
        try isEmpty(rig)
    }
}
