import Darwin
import Foundation
import os
@testable import ProsperApp
import XCTest

/// /bin/sleep in a folder. Not Foundation's `Process`: ended from another thread as these rows do it, about 1 of 20 ends did
/// not wake its `waitUntilExit`, though the program was gone and `isRunning` false (#2960); this way 0 of 600.
final class Sleeper: Sendable {
    let processIdentifier: pid_t
    private let ended = OSAllocatedUnfairLock(initialState: false)

    /// `reads`: a file it has open as its input; `input`: a descriptor for that, which stays the caller's.
    init(in folder: String, reads file: String? = nil, input: Int32? = nil) throws {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addchdir_np(&actions, folder)
        if let input { posix_spawn_file_actions_adddup2(&actions, input, 0) } else {
            posix_spawn_file_actions_addopen(&actions, 0, file ?? "/dev/null", O_RDONLY, 0)
        }
        for fd in [Int32(1), 2] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_WRONLY, 0) }
        var args: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("300"), nil]
        defer { args.forEach { free($0) } }
        var pid: pid_t = 0
        let failed = posix_spawn(&pid, "/bin/sleep", &actions, &attributes, &args, nil)
        guard failed == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failed) ?? .EIO) }
        processIdentifier = pid
    }

    /// Ended and waited for, once: after that its number can be another program's.
    func end() {
        ended.withLock {
            guard !$0 else { return }
            $0 = true
            kill(processIdentifier, SIGKILL)
            while waitpid(processIdentifier, nil, 0) < 0, errno == EINTR {}
        }
    }
}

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

    private func sleeper(in folder: String, reads file: String? = nil, input: Int32? = nil) throws -> Sleeper {
        let p = try Sleeper(in: folder, reads: file, input: input)
        addTeardownBlock { p.end() }
        return p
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
        let data = "/System/Volumes/Data"
        for (c, p, yes) in [("/a/b", "/a/b", true), ("/a/b/c", "/a/b", true), ("/a/bc", "/a/b", false), ("/a", "/a/b", false),
                            ("/A/B/c", "/a/b", true), ("/a/e\u{301}/x", "/a/\u{e9}", true), ("/a", "/", true),
                            (data + "/a/b/c", "/a/b", true), ("/a/b/c", data + "/a/b", true), (data + "/a/b", data + "/a/b", true),
                            ("/system/volumes/DATA/a/b", "/a/b", true), (data + "/a/bc", "/a/b", false), ("/a/b", data, true),
                            (data + "/a", data, true), (data, "/a", false), (data + "base/a", "/base", false), ("/a", data + "base", false)] {
            XCTAssertEqual(F.isIn(F.folded(c), F.folded(p)), yes, "\(c) in \(p)")
            XCTAssertEqual(CleanupFinder.isIn(c, p), yes, "\(c) in \(p), as the finder asks")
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

    /// #2960: the standard input of the program is a terminal of the row's own, which is then taken away (revoke).
    func testADeadOpenFileIsClosed() async throws {
        let at = try places()
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        XCTAssertGreaterThanOrEqual(master, 0)
        defer { close(master) }
        XCTAssertEqual(grantpt(master), 0)
        XCTAssertEqual(unlockpt(master), 0)
        let name = String(cString: try XCTUnwrap(ptsname(master)))
        let slave = open(name, O_RDWR | O_NOCTTY)
        XCTAssertGreaterThanOrEqual(slave, 0)
        let pid = try sleeper(in: "/", input: slave).processIdentifier
        close(slave)
        func asked() -> F.Calls.Got {
            let b = UnsafeMutableRawBufferPointer.allocate(byteCount: MemoryLayout<vnode_fdinfowithpath>.size, alignment: 16)
            defer { b.deallocate() }
            return F.Calls.live.fileInfo(pid, 0, b)
        }
        XCTAssertGreaterThan(asked().count, 0, "a living terminal is told")
        XCTAssertEqual(revoke(name), 0)
        let dead = asked()
        XCTAssertLessThanOrEqual(dead.count, 0)
        XCTAssertEqual(dead.code, ENOENT)
        var calls = only { [pid] }
        calls.isApple = { _ in false }
        let a = await F.look(for: [at.here], calls: calls)
        XCTAssertEqual(a[at.here], .free)
        XCTAssertEqual(a.passedOver, 0)
    }

    /// The same answer about the current folder or the list of files is no closed file.
    func testNoSuchFileForAnythingButOneFileIsNotPassedOver() async throws {
        let at = try places()
        let pid = try sleeper(in: "/").processIdentifier
        for (flavor, part) in [(PROC_PIDVNODEPATHINFO, F.Unread.Part.folder), (PROC_PIDLISTFDS, .files), (PROC_PIDREGIONPATHINFO, .mapped)] {
            let a = await F.look(for: [at.here], calls: refusing([pid], flavor, ENOENT))
            XCTAssertEqual(unread(a[at.here]), [F.Unread(pid: pid, program: "sleep", isApple: true, part: part, code: ENOENT)])
        }
    }

    /// The live calls, but one kind of question is refused.
    private func refusing(_ pids: [pid_t], _ refused: Int32, _ code: Int32) -> F.Calls {
        var calls = only { pids }
        let live = calls.info
        calls.info = { pid, flavor, arg, b in flavor == refused ? (0, code) : live(pid, flavor, arg, b) }
        return calls
    }

    /// #2960: macOS shows some files to nobody but its own programs.
    func testAFileOnlyApplesProgramsMaySeeIsPassedOverAndCounted() async throws {
        let at = try places()
        let one = try sleeper(in: "/").processIdentifier, two = try sleeper(in: at.inside).processIdentifier
        func look(_ codes: [Int32: Int32], apple: Bool = true) async -> F.Looked {
            var calls = only { [one, two] }
            let live = calls.fileInfo
            calls.fileInfo = { pid, fd, b in
                if let code = codes[fd] { return (0, code) }
                return live(pid, fd, b)
            }
            if !apple { calls.isApple = { _ in false } }
            return await F.look(for: [at.here, at.beside], calls: calls)
        }
        let over = await look([0: EPERM, 1: EPERM])
        XCTAssertEqual(over[at.beside], .free)
        XCTAssertEqual(over.passedOver, 4)
        XCTAssertEqual(uses(over[at.here]).map(\.pid), [two], "a use is told all the same")
        let clean = await look([:])
        XCTAssertEqual(clean.passedOver, 0)

        let other = await look([0: EPERM], apple: false)
        XCTAssertEqual(unread(other[at.beside]).map(\.program), ["sleep", "sleep"])
        XCTAssertEqual(unread(other[at.beside]).map(\.isApple), [false, false])
        XCTAssertEqual(other.passedOver, 0)
        let more = await look([0: EPERM, 1: EIO])
        XCTAssertEqual(unread(more[at.beside]).map(\.code), [EIO, EIO], "another file was not read, for another reason")
        for (flavor, part) in [(PROC_PIDVNODEPATHINFO, F.Unread.Part.folder), (PROC_PIDLISTFDS, .files), (PROC_PIDREGIONPATHINFO, .mapped)] {
            let a = await F.look(for: [at.beside], calls: refusing([one], flavor, EPERM))
            XCTAssertEqual(unread(a[at.beside]), [F.Unread(pid: one, program: "sleep", isApple: true, part: part, code: EPERM)])
            XCTAssertEqual(a.passedOver, 0)
        }
    }

    /// One refused file of a program that is not Apple's, and one the kernel names without a path.
    func testAFileThatIsRefusedOrHasNoPathIsNotPassedOver() async throws {
        let at = try places()
        let file = try put(at.here + "/a.txt")
        let pid = try sleeper(in: "/", reads: file).processIdentifier
        for (code, part) in [(EPERM, F.Unread.Part.file), (0, .file)] {
            var calls = only { [pid] }
            let live = calls.fileInfo
            if code == EPERM { calls.isApple = { _ in false } }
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
            var calls = only { listedStill || !gone.withLock { $0 } ? [stays, pid] : [stays] }
            let live = calls.info
            calls.info = { q, flavor, arg, b in
                if q == pid, flavor == PROC_PIDLISTFDS {
                    p.end()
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
        let a = await F.look(for: [at.here, at.beside, at.inside], limit: 60)
        let took = ContinuousClock.now - start
        XCTAssertEqual(uses(a[at.here]), [F.Use(pid: pid, program: "sleep", how: .folder)])
        XCTAssertEqual(uses(a[at.beside]), [])
        XCTAssertEqual(uses(a[at.inside]), [])
        print("ProcessFolders real list: \(took), free \(a.answers.values.filter { $0 == .free }.count) of 2 unused folders, "
              + "files passed over \(a.passedOver), \(a[at.beside].map(CleanupPrograms.open).map { "\($0)" } ?? "no answer")")
    }

    // MARK: The adapter (#2960)

    func testTheAdapterSaysTheSameInWords() async throws {
        let open = CleanupPrograms.open
        XCTAssertEqual(open(.free), .free)
        let uses = [F.How.folder, .file, .mapped].enumerated().map { F.Use(pid: pid_t($0 + 1), program: "sleep", how: $1) }
        XCTAssertEqual(open(.used(by: F.Told(uses))), .used([.init(pid: 1, program: "sleep", how: "runs in it"),
                                                            .init(pid: 2, program: "sleep", how: "has a file open"),
                                                            .init(pid: 3, program: "sleep", how: "has a file loaded")], count: 3))
        let many = F.Told((1...30).map { F.Use(pid: $0, program: "sleep", how: .file) })
        guard case .used(let first, let count) = open(.used(by: many)) else { return XCTFail("used stays used") }
        XCTAssertEqual(first.count, 20)
        XCTAssertEqual(count, 30)

        func unread(_ names: [String], _ part: F.Unread.Part = .file, _ code: Int32 = EPERM) -> CleanupOpen {
            open(.cannotTell(.unread(F.Told(names.enumerated().map {
                F.Unread(pid: pid_t($0 + 1), program: $1, isApple: false, part: part, code: code)
            }))))
        }
        XCTAssertEqual(unread(["a", "a", "b\u{202E}\n"]),
                       .cannotTell("could not see all that is open in a (an open file: not allowed), b (an open file: not allowed)"))
        XCTAssertEqual(unread(["", "b", "c", "d"], .folder, EIO),
                       .cannotTell("could not see all that is open in program 1 (its folder: error 5), b (its folder: error 5), c (its folder: error 5) and others"))
        XCTAssertEqual(open(.cannotTell(.keepsStarting(1))), .keepsStarting, "a case of its own: a new try can have an answer")
        for why in [F.Why.folder, .processList(0), .tooSlow, .cancelled] {
            guard case .cannotTell(let words) = open(.cannotTell(why)) else { return XCTFail("\(why) is no answer") }
            XCTAssertFalse(words.isEmpty)
        }
    }

    func testTheAdapterAsksNothingInATestByItselfAndEndsWithItsTask() async throws {
        let at = try places()
        let none = await CleanupPrograms().look(for: [at.here])
        XCTAssertEqual(none, CleanupOpened(), "no answer, so in use; the real list is not asked for")

        let entered = expectation(description: "entered")
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        var calls = F.Calls.live
        calls.pids = { _ in entered.fulfill(); hold.wait(); return (0, EPERM) }
        let hangs = CleanupPrograms(calls: calls, limit: 60)
        let t = Task { await hangs.look(for: [at.here]) }
        await fulfillment(of: [entered], timeout: 20)
        t.cancel()
        let stopped = await t.value
        XCTAssertEqual(stopped, CleanupOpened(answers: [at.here: .cannotTell("stopped before the answer")]))
    }
}
