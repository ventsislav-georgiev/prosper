import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3050: scans that end early, and what is left then.
final class ProcessMemoryScanLifeTests: XCTestCase {
    private static let start: UInt64 = 0x10000
    private static let page = UInt64(FakeTarget.page)

    /// Every slot of 12 pages holds 7: three pieces, dense in every scan.
    private func full() -> FakeTarget {
        let sevens = [Int32](repeating: 7, count: 12 * FakeTarget.page / 4).withUnsafeBytes(Array.init)
        return FakeTarget([(Self.start, sevens)])
    }

    /// Runs `body` while the read with this number, counted from now, is held.
    private func whileHeld(_ target: FakeTarget, read number: Int, _ start: (@escaping @Sendable (ScanEnd) -> Void) throws -> Void,
                           _ body: () throws -> Void) throws -> ScanEnd? {
        let stop = ReadStop(), wanted = target.reads + number
        target.onRead = { if $0 == wanted { stop.hold() } }
        let end = Shared<[ScanEnd]>([])
        let done = expectation(description: "done")
        try start { ended in
            end.change { $0.append(ended) }
            done.fulfill()
        }
        XCTAssertTrue(stop.waitUntilHeld())
        defer { target.onRead = { _ in } }
        do { try body() } catch { stop.letGo(); throw error }
        stop.letGo()
        wait(for: [done], timeout: 60)
        XCTAssertEqual(end.value.count, 1)
        return end.value.last
    }

    // MARK: Cancel (row 12)

    func testCancelDuringTheFirstMiddleAndLastPieceKeepsTheResultBefore() throws {
        let target = full(), settings = scanSettings(tempDir())
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.exact, "7")), .done)
        let before = session.result
        XCTAssertEqual(before?.count, 12 * FakeTarget.page / 4)
        for piece in 1...3 {
            let reads = target.reads
            let end = try whileHeld(target, read: piece, { try session.next(scanRule(.same), done: $0) }) {
                session.cancel()
                session.cancel()
            }
            XCTAssertEqual(end, .stopped(.cancelled))
            XCTAssertEqual(target.reads - reads, piece, "no piece is started after a cancel")
            XCTAssertTrue(session.result === before)
            XCTAssertTrue(session.undoResult == nil && session.progress == nil)
            XCTAssertEqual([settings.buffers.live, settings.files.live], [0, 1], "only the file of the result before")
        }
        session.cancel()
        XCTAssertEqual(try next(session, scanRule(.same)), .done, "a cancel with no scan does not end the one after it")
        XCTAssertEqual(session.result?.count, before?.count)
    }

    func testCancelOfTheFirstScanBeforeItsFirstPieceLeavesNothing() throws {
        let target = full(), settings = scanSettings(tempDir())
        let session = ScanSession(memory: target, settings: settings)
        let end = try whileHeld(target, read: 1, { try session.first(scanRule(.unknown), done: $0) }) { session.cancel() }
        XCTAssertEqual(end, .stopped(.cancelled))
        XCTAssertTrue(session.result == nil)
        XCTAssertEqual([settings.buffers.live, settings.files.live], [0, 0])
    }

    func testCancelIsSeenWhileABadPieceIsHalved() throws {
        let target = full(), settings = scanSettings(tempDir())
        for page in 0..<UInt64(12) { target.spoil(page: Self.start + page * Self.page) }
        let session = ScanSession(memory: target, settings: settings)
        let end = try whileHeld(target, read: 2, { try session.first(scanRule(.unknown), done: $0) }) { session.cancel() }
        XCTAssertEqual(end, .stopped(.cancelled))
        XCTAssertEqual(target.reads, 2)
    }

    // MARK: The session goes

    func testADroppedSessionEndsItsScanAndLeavesNoFile() throws {
        let target = full(), folder = tempDir(), settings = scanSettings(folder)
        var session: ScanSession? = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(XCTUnwrap(session), scanRule(.exact, "7")), .done)
        weak var gone = session
        let reads = target.reads
        let atTheEnd = Shared(-1)
        // At the second read the scan has a file of its own beside that of the result.
        let end = try whileHeld(target, read: 2, { done in
            try session?.next(scanRule(.same)) { end in
                atTheEnd.value = settings.files.live
                done(end)
            }
        }) {
            XCTAssertEqual(settings.files.live, 2)
            session = nil
            XCTAssertTrue(gone == nil, "a running scan does not hold the session")
        }
        XCTAssertEqual(end, .stopped(.cancelled))
        XCTAssertEqual(target.reads - reads, 2)
        XCTAssertEqual(atTheEnd.value, 0, "nothing is held any more when it says so")
        XCTAssertEqual([settings.buffers.live, settings.files.live], [0, 0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testClearDuringAScanFreesAllAndTheNextFirstScanWorks() throws {
        let target = full(), settings = scanSettings(tempDir())
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(try next(session, scanRule(.same)), .done)
        let end = try whileHeld(target, read: 3, { try session.next(scanRule(.same), done: $0) }) {
            session.clear()
            XCTAssertThrowsError(try session.first(scanRule(.unknown)) { _ in }) {
                XCTAssertEqual($0 as? ScanRefusal, .alreadyScanning)
            }
        }
        XCTAssertEqual(end, .stopped(.cancelled))
        XCTAssertTrue(session.result == nil && session.undoResult == nil)
        XCTAssertEqual(settings.files.live, 0)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(settings.files.live, 1)
    }

    // MARK: Files and target (row 15)

    func testAWriteThatFailsHalfWayKeepsTheResultsBefore() throws {
        let target = full(), folder = tempDir()
        var settings = scanSettings(folder)
        let left = Shared(Int.max)
        settings.calls.write = { file, bytes, count, offset in
            let now = left.change { left in
                defer { left -= min(left, count) }
                return min(left, count)
            }
            if now == 0 { errno = ENOSPC; return -1 }
            return pwrite(file, bytes, now, offset)
        }
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(try next(session, scanRule(.same)), .done)
        let held = session.result, back = session.undoResult
        let places = try addresses(session)

        left.value = 5 * FakeTarget.page + 100
        let end = try next(session, scanRule(.same))
        XCTAssertEqual(end, .stopped(.file(OldValueFault(step: .write, code: ENOSPC))))
        XCTAssertTrue(session.result === held && session.undoResult === back)
        XCTAssertEqual(try addresses(session), places)
        XCTAssertEqual(try session.result?.places(from: 5, limit: 1).last?.bytes, [7, 0, 0, 0])
        XCTAssertEqual([settings.buffers.live, settings.files.live], [0, 2])

        left.value = Int.max
        XCTAssertEqual(try next(session, scanRule(.same)), .done, "the scan works again when there is room")
    }

    func testOldValuesThatCannotBeReadEndTheScan() throws {
        let target = full()
        var settings = scanSettings(tempDir())
        let answer = Shared(0)
        settings.calls.read = { file, bytes, count, offset in
            if answer.value < 0 { errno = EIO }
            return answer.value > 0 ? pread(file, bytes, min(count, answer.value), offset) : answer.value
        }
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        for bad in [-1, 0] {
            answer.value = bad
            XCTAssertEqual(try next(session, scanRule(.same)), .stopped(.file(OldValueFault(step: .read, code: EIO))))
            XCTAssertThrowsError(try session.result?.places(from: 0, limit: 1))
        }
        XCTAssertEqual(session.result?.kind, .unknown)
        answer.value = 1000
        XCTAssertEqual(try next(session, scanRule(.same)), .done, "short answers are asked again")
        XCTAssertEqual(session.result?.count, 12 * FakeTarget.page / 4)
    }

    func testAFolderThatIsAFileOrALinkIsRefusedWithoutAWord() throws {
        let folder = tempDir()
        let file = folder.appendingPathComponent("file"), link = folder.appendingPathComponent("link")
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        for bad in [file, link] {
            let session = ScanSession(memory: full(), settings: scanSettings(bad))
            guard case .stopped(.file(let fault))? = try first(session, scanRule(.unknown)) else {
                XCTFail("\(bad.lastPathComponent) was taken")
                continue
            }
            XCTAssertEqual(fault.step, .folder)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["file", "link"])
    }

    func testTheTargetEndsInTheMiddle() throws {
        let target = full(), settings = scanSettings(tempDir())
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.exact, "7")), .done)
        let held = session.result
        let end = try whileHeld(target, read: 2, { try session.next(scanRule(.same), done: $0) }) { target.end() }
        XCTAssertEqual(end, .stopped(.targetGone))
        XCTAssertTrue(session.result === held)
        XCTAssertEqual([settings.buffers.live, settings.files.live], [0, 1])
        XCTAssertEqual(try first(session, scanRule(.unknown)), .stopped(.targetGone), "the list of regions says it too")
        XCTAssertTrue(session.result === held)
    }

    // MARK: Two at once

    func testASecondScanWhileOneRunsIsRefused() throws {
        let target = full()
        let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(try next(session, scanRule(.same)), .done)
        let end = try whileHeld(target, read: 2, { try session.next(scanRule(.same), done: $0) }) {
            for start in [{ try session.first($0, done: $1) }, { try session.next($0, done: $1) }]
                as [(ScanRule, @escaping @Sendable (ScanEnd) -> Void) throws -> Void] {
                XCTAssertThrowsError(try start(scanRule(.exact, "7")) { _ in XCTFail("a refused scan has no end") }) {
                    XCTAssertEqual($0 as? ScanRefusal, .alreadyScanning)
                }
            }
            XCTAssertFalse(session.undo())
            XCTAssertEqual(session.progress, ScanProgress(done: 4 * Self.page, all: 12 * Self.page))
        }
        XCTAssertEqual(end, .done)
        XCTAssertTrue(session.undo())
    }

    func testRulesThatDoNotFitThePlaceAreRefused() throws {
        let session = ScanSession(memory: full(), settings: scanSettings(tempDir()))
        func refusal(_ start: @autoclosure () throws -> Void) -> ScanRefusal? {
            do { try start(); return nil } catch { return error as? ScanRefusal }
        }
        let same = try scanRule(.same), exact = try scanRule(.exact, "7"), unknown = try scanRule(.unknown)
        let float = try scanRule(.same, type: .float)
        XCTAssertEqual(refusal(try session.next(exact) { _ in }), .needsEarlierScan)
        XCTAssertEqual(refusal(try session.first(same) { _ in }), .needsEarlierScan)
        XCTAssertEqual(refusal(try session.first(exact, step: 0) { _ in }), .badStep)
        XCTAssertEqual(refusal(try session.first(exact, step: 3) { _ in }), .badStep)
        XCTAssertEqual(try first(session, exact), .done)
        XCTAssertEqual(refusal(try session.next(unknown) { _ in }), .firstScanOnly)
        XCTAssertEqual(refusal(try session.next(float) { _ in }), .otherType(.int32))
        XCTAssertTrue(session.progress == nil)
    }
}
