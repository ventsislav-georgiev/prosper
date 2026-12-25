import Darwin
import Foundation
import os
@testable import ProsperApp
import XCTest

/// #2959: the programs here are /bin/sleep, started by the row and ended by their recorded number, in the row's own
/// folder. All but the last row list only these programs: on a real Mac some process is always unreadable.
final class ProcessFoldersTests: XCTestCase {
    private typealias F = ProcessFolders

    /// The folder "here" of the row, one beside it whose name starts the same, and one inside.
    private func places() throws -> (top: String, here: String, beside: String, inside: String) {
        let top = try XCTUnwrap(CleanupFinder.realPath(tempDir().path))
        for p in ["here/in", "here2"] {
            try FileManager.default.createDirectory(atPath: top + "/" + p, withIntermediateDirectories: true)
        }
        return (top, top + "/here", top + "/here2", top + "/here/in")
    }

    private func sleeper(in folder: String, reads file: String? = nil) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["300"]
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        p.standardInput = try file.map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) } ?? FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        addTeardownBlock { Self.end(p) }
        return p
    }

    private static func end(_ p: Process) {
        guard p.isRunning else { return }
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
    }

    private func put(_ path: String) throws -> String {
        try Data(repeating: 65, count: 20_000).write(to: URL(fileURLWithPath: path))
        return path
    }

    /// The live calls, with a process list of the row's own.
    private func only(_ pids: @escaping @Sendable () -> [pid_t]) -> F.Calls {
        var c = F.Calls.live
        c.pids = { Self.fill($0, pids()) }
        return c
    }

    /// As the kernel answers: without a buffer the room needed, else as many as fit.
    private static func fill(_ b: UnsafeMutableRawBufferPointer, _ pids: [pid_t], says need: Int? = nil) -> F.Calls.Got {
        guard b.baseAddress != nil else { return (Int32(4 * (need ?? pids.count)), 0) }
        let n = min(pids.count, b.count / 4)
        for i in 0..<n { b.storeBytes(of: pids[i], toByteOffset: 4 * i, as: pid_t.self) }
        return (Int32(4 * n), 0)
    }

    private func uses(_ a: F.Answer?) -> [F.Use] {
        if case .used(let by)? = a { return by.first }
        return []
    }

    private func unread(_ a: F.Answer?) -> [F.Unread] {
        if case .cannotTell(.unread(let t))? = a { return t.first }
        return []
    }

    // MARK: What a use is

    func testACurrentFolderInItIsAUseAndOneAboveOrBesideIsNot() async throws {
        let at = try places()
        let pid = try sleeper(in: at.inside).processIdentifier
        let above = try sleeper(in: at.top).processIdentifier
        let a = await F.look(for: [at.here, at.inside, at.beside], calls: only { [pid, above] })
        let use = [F.Use(pid: pid, program: "sleep", how: .folder)]
        XCTAssertEqual(uses(a[at.here]), use)
        XCTAssertEqual(uses(a[at.inside]), use)
        XCTAssertEqual(a[at.beside], .free)
        XCTAssertEqual(a[at.beside]?.notSeen, [.otherUsers, .root])
    }

    func testAnOpenFileIsAUseAlsoOnceItIsDeleted() async throws {
        let at = try places()
        let file = try put(at.inside + "/a.txt")
        let pid = try sleeper(in: "/", reads: file).processIdentifier
        let calls = only { [pid] }
        let use = [F.Use(pid: pid, program: "sleep", how: .file)]
        let open = await F.look(for: [at.here, at.beside], calls: calls)
        XCTAssertEqual(uses(open[at.here]), use)
        XCTAssertEqual(open[at.beside], .free)
        try FileManager.default.removeItem(atPath: at.inside)
        let deleted = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(uses(deleted[at.here]), use)
    }

    /// The file is mapped and closed; the process is this one.
    func testAMappedFileOfThisProcessIsAUse() async throws {
        let at = try places()
        let fd = open(try put(at.here + "/m.bin"), O_RDONLY)
        let m = mmap(nil, 16_384, PROT_READ, MAP_SHARED, fd, 0)
        close(fd)
        XCTAssertTrue(m != MAP_FAILED)
        defer { if m != MAP_FAILED { munmap(m, 16_384) } }
        let me = getpid()
        let a = await F.look(for: [at.here], calls: only { [me] })
        XCTAssertEqual(uses(a[at.here]).map(\.pid), [me])
        XCTAssertEqual(uses(a[at.here]).map(\.how), [.mapped])
    }

    func testAFolderAskedThroughALinkIsTheRealOne() async throws {
        let at = try places()
        let link = at.top + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: at.here)
        let pid = try sleeper(in: at.here).processIdentifier
        let a = await F.look(for: [link, at.top + "/gone", "here"], calls: only { [pid] })
        XCTAssertEqual(uses(a[link]).map(\.pid), [pid])
        XCTAssertEqual(a[at.top + "/gone"], .cannotTell(.folder))
        XCTAssertEqual(a["here"], .cannotTell(.folder))
    }

    func testPathsAreComparedAsTheFinderDoes() {
        for (c, p) in [("/a/b", "/a/b"), ("/a/b/c", "/a/b"), ("/a/bc", "/a/b"), ("/a", "/a/b"), ("/A/B/c", "/a/b"),
                       ("/a/e\u{301}/x", "/a/\u{e9}"), ("/a", "/")] {
            XCTAssertEqual(F.isIn(F.folded(c), F.folded(p)), CleanupFinder.isIn(c, p), "\(c) in \(p)")
        }
        XCTAssertEqual(F.folded("/System/Volumes/Data/Users/example"), F.folded("/Users/example"))
        XCTAssertEqual(F.folded("/System/Volumes/Database"), Array("/system/volumes/database".utf8))
    }

    // MARK: What cannot be read

    func testAProcessThatCannotBeReadIsToldAndHidesNoUse() async throws {
        let at = try places()
        let bad = try sleeper(in: "/").processIdentifier
        let good = try sleeper(in: at.here).processIdentifier
        var calls = only { [bad, good] }
        let live = calls.info
        calls.info = { pid, flavor, arg, b in
            pid == bad && flavor == PROC_PIDVNODEPATHINFO ? (0, EPERM) : live(pid, flavor, arg, b)
        }
        let a = await F.look(for: [at.here, at.beside], calls: calls)
        XCTAssertEqual(uses(a[at.here]).map(\.pid), [good])
        XCTAssertEqual(unread(a[at.beside]), [F.Unread(pid: bad, program: "sleep", isApple: true, part: .folder, code: EPERM)])
        XCTAssertFalse(F.Calls.live.isApple(-1))
    }

    /// One refused file, and one the kernel names without a path.
    func testAFileThatIsRefusedOrHasNoPathIsNotPassedOver() async throws {
        let at = try places()
        let file = try put(at.here + "/a.txt")
        let pid = try sleeper(in: "/", reads: file).processIdentifier
        for (code, part) in [(EPERM, F.Unread.Part.file), (0, .file)] {
            var calls = only { [pid] }
            let live = calls.fileInfo
            calls.fileInfo = { p, fd, b in
                guard fd == 0 else { return live(p, fd, b) }
                if code != 0 { return (0, code) }
                let got = live(p, fd, b)
                b[MemoryLayout<proc_fileinfo>.size + MemoryLayout<vnode_info>.size] = 0
                return got
            }
            let a = await F.look(for: [at.here], calls: calls)
            XCTAssertEqual(unread(a[at.here]).map(\.part), [part])
            XCTAssertEqual(unread(a[at.here]).map(\.code), [code])
        }
    }

    func testAListThatIsFullIsAskedAgainAndOneThatStaysFullOrIsShortIsNoAnswer() async throws {
        let at = try places()
        let pid = try sleeper(in: at.here).processIdentifier
        var calls = F.Calls.live
        // Says there is one, and there are 100; the one that counts is the last.
        calls.pids = { Self.fill($0, [pid_t](repeating: 0, count: 99) + [pid], says: 1) }
        let more = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(uses(more[at.here]).map(\.pid), [pid])
        calls.pids = { $0.baseAddress == nil ? (4, 0) : (Int32($0.count), 0) }
        let full = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(full[at.here], .cannotTell(.processList(0)))
        calls.pids = { $0.baseAddress == nil ? (4, 0) : (6, 0) }
        let short = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(short[at.here], .cannotTell(.processList(0)))
        calls.pids = { _ in (0, EPERM) }
        let none = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(none[at.here], .cannotTell(.processList(EPERM)))
    }

    // MARK: Programs that come and go

    /// The program ends between two calls about it. Gone from the next listing it is no failure; listed still, it is.
    func testAProgramThatEndsDuringTheLookIsNoFailureOnceItIsGone() async throws {
        for listedStill in [false, true] {
            let at = try places()
            let stays = try sleeper(in: "/").processIdentifier
            let p = try sleeper(in: at.here)
            let pid = p.processIdentifier
            let gone = OSAllocatedUnfairLock(initialState: false)
            nonisolated(unsafe) let ends = p
            var calls = only { listedStill || !gone.withLock { $0 } ? [stays, pid] : [stays] }
            let live = calls.info
            calls.info = { q, flavor, arg, b in
                if q == pid, flavor == PROC_PIDLISTFDS {
                    Self.end(ends)
                    gone.withLock { $0 = true }
                }
                return live(q, flavor, arg, b)
            }
            let a = await F.look(for: [at.here], calls: calls)
            XCTAssertEqual(a[at.here], listedStill ? .cannotTell(.keepsStarting(1)) : .free)
        }
    }

    /// Ended, and its parent has not asked for it yet: it is listed for good and has nothing open.
    func testAnEndedProgramThatIsStillListedHasNothingOpen() async throws {
        let at = try places()
        var pid: pid_t = 0
        var args: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { free(args[0]) }
        XCTAssertEqual(posix_spawn(&pid, "/usr/bin/true", nil, nil, &args, nil), 0)
        let ended = pid
        defer { waitpid(ended, nil, 0) }
        var info = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(ended), &info, WEXITED | WNOWAIT), 0)
        let stays = try sleeper(in: "/").processIdentifier
        let a = await F.look(for: [at.here], calls: only { [ended, stays] })
        XCTAssertEqual(a[at.here], .free)
    }

    func testAProgramThatStartsDuringTheLookIsLookedAtTwiceAtMost() async throws {
        let at = try places()
        let first = try sleeper(in: "/").processIdentifier
        let new = try sleeper(in: at.here).processIdentifier
        let asked = OSAllocatedUnfairLock(initialState: 0)
        // Every listing asks twice: for the room, then for the list.
        let a = await F.look(for: [at.here], calls: only {
            asked.withLock { $0 += 1; return $0 } <= 2 ? [first] : [first, new]
        })
        XCTAssertEqual(uses(a[at.here]).map(\.pid), [new])

        let others = try (0..<4).map { _ in try sleeper(in: "/").processIdentifier }
        asked.withLock { $0 = 0 }
        let b = await F.look(for: [at.here], calls: only {
            let n = asked.withLock { $0 += 1; return $0 }
            return Array(others.prefix((n + 1) / 2))
        })
        XCTAssertEqual(b[at.here], .cannotTell(.keepsStarting(1)))
        XCTAssertEqual(asked.withLock { $0 }, 8)
    }

    // MARK: The end of a look

    func testALookThatHangsEndsAtTheLimitAndWhenItIsCancelled() async throws {
        let at = try places()
        let entered = expectation(description: "entered")
        entered.expectedFulfillmentCount = 2
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal(); hold.signal() }
        var calls = F.Calls.live
        calls.pids = { _ in entered.fulfill(); hold.wait(); return (0, EPERM) }
        let hangs = calls
        let late = await F.look(for: [at.here], calls: hangs, limit: 0.3)
        XCTAssertEqual(late[at.here], .cannotTell(.tooSlow))
        let t = Task { await F.look(for: [at.here], calls: hangs, limit: 60) }
        await fulfillment(of: [entered], timeout: 20)
        t.cancel()
        let stopped = await t.value
        XCTAssertEqual(stopped[at.here], .cannotTell(.cancelled))
    }

    /// The real list of this Mac. It never says "free" while a process was not read; whether one is, differs by Mac.
    func testTheRealListFindsAProgramOfThisRow() async throws {
        let at = try places()
        let pid = try sleeper(in: at.here).processIdentifier
        let start = ContinuousClock.now
        let a = await F.look(for: [at.here, at.beside], limit: 60)
        let took = ContinuousClock.now - start
        XCTAssertEqual(uses(a[at.here]), [F.Use(pid: pid, program: "sleep", how: .folder)])
        XCTAssertEqual(uses(a[at.beside]), [])
        if case .cannotTell(.unread(let t))? = a[at.beside] {
            print("ProcessFolders real list: \(took), not read in full \(t.count), of Apple \(t.first.filter(\.isApple).count), "
                  + "codes \(Set(t.first.map(\.code)).sorted())")
        } else {
            print("ProcessFolders real list: \(took), \(String(describing: a[at.beside]))")
        }
    }
}
