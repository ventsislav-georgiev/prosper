import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3068: who is at the other end of a pipe, also when a process turned into another program. The last rows do that with
/// real processes and the helper's made-up display.
final class StagePeerTests: XCTestCase {
    private var open: [Int32] = []
    override func tearDown() { open.forEach { close($0) }; open = [] }

    private func pair() throws -> (prosper: Int32, helper: Int32) {
        let ends = try XCTUnwrap(StagePipe.pair())
        open += [ends.prosper, ends.helper]
        return ends
    }

    /// The pair has this process at both ends.
    private func peer(_ change: (inout StagePeer) -> Void = { _ in }) -> StagePeer {
        var p = StagePeer(identifier: "org.example.right") { getpid() }
        p.team = { "TEAM123456" }
        p.signed = { _, team, identifier in team == "TEAM123456" && identifier == "org.example.right" }
        change(&p)
        return p
    }

    private static func changed(_ token: Data?, value: Int) -> Data? {
        guard var token, token.count == 32 else { return nil }
        token[value * 4] ^= 1
        return token
    }

    func testOnlyTheRightProcessIsProven() throws {
        let pipe = try pair().helper
        func isProven(_ change: (inout StagePeer) -> Void = { _ in }) -> Bool { peer(change).prove(pipe) != nil }
        XCTAssertTrue(isProven(), "user and token are read from the real socket")
        XCTAssertFalse(isProven { $0.signed = { _, _, _ in false } }, "a foreign or unsigned one")
        XCTAssertFalse(isProven { $0.team = { nil } }, "a build without a team trusts nobody, as the port keeper")
        XCTAssertFalse(isProven { $0.user = { _ in getuid() + 1 } }, "another user made the pair")
        XCTAssertFalse(isProven { $0.token = { Self.changed(PortKeeper.systemPeerToken($0), value: 1) } }, "another user's process")
        XCTAssertFalse(isProven { $0.token = { _ in nil } })
        XCTAssertFalse(isProven { $0.token = { _ in Data([1, 2, 3]) } })
        XCTAssertFalse(isProven { $0.pid = { getppid() } }, "a pipe that leads to somebody else")
        XCTAssertTrue(peer().prove(-1) == nil, "no pipe at all")
    }

    func testEachSideLooksForTheOther() throws {
        let pipe = try pair().helper
        for (who, pid, identifier) in [(StagePeer.parent(), getppid(), "eu.illegible.prosper"), (StagePeer.child(4711), 4711, "ProsperAppStage"),
                                       (StagePeer.parent(identifier: "ProsperMemoryTool"), getppid(), "ProsperMemoryTool")] {
            XCTAssertEqual(who.pid(), pid)
            XCTAssertEqual(who.identifier, identifier)
            var signed = who
            signed.pid = { getpid() }
            XCTAssertTrue(signed.prove(pipe) == nil, "the shipped check: xctest is signed as neither")
            signed.team = { "TEAM123456" }
            XCTAssertTrue(signed.prove(pipe) == nil, "also with a team")
        }
    }

    func testBytesThatAreThereAlreadyAreNoProofAndStayThere() throws {
        let ends = try pair()
        XCTAssertEqual(Darwin.send(ends.prosper, [7], 1, 0), 1)
        XCTAssertTrue(peer().prove(ends.helper) == nil)
        XCTAssertTrue(peer { $0.skipsSignature = true }.prove(ends.helper) == nil, "the made-up parent skips the signature only")
        XCTAssertEqual(StagePipe.receive(ends.helper), .bytes([7]))
        XCTAssertTrue(peer().prove(ends.helper) != nil)
    }

    func testTheWholeTokenMustStayTheSame() throws {
        let ends = try pair()
        for value in 0..<8 {   // 5 is the process, 7 its version
            let isLater = Flag()
            let proven = try XCTUnwrap(peer {
                $0.token = { let t = PortKeeper.systemPeerToken($0); return isLater.now ? Self.changed(t, value: value) : t }
            }.prove(ends.helper))
            XCTAssertEqual(proven.look(ends.helper), .same)
            let token = try XCTUnwrap(PortKeeper.systemPeerToken(ends.helper))
            XCTAssertTrue(proven.isToken(token))
            XCTAssertFalse(try proven.isToken(XCTUnwrap(Self.changed(token, value: value))), "value \(value)")
            isLater.now = true
            XCTAssertEqual(proven.look(ends.helper), .other, "value \(value)")
        }
    }

    func testATokenThatIsGoneIsTheEndOnlyWithThePipesEnd() throws {
        let ends = try XCTUnwrap(StagePipe.pair()), isLater = Flag()
        defer { close(ends.helper) }
        let proven = try XCTUnwrap(peer { $0.token = { isLater.now ? nil : PortKeeper.systemPeerToken($0) } }.prove(ends.helper))
        isLater.now = true
        XCTAssertEqual(proven.look(ends.helper), .other, "somebody still holds the other end")
        close(ends.prosper)
        XCTAssertEqual(proven.look(ends.helper), .gone(rest: []))
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var now: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    // MARK: Step 0: the parent is still the program that started us

    /// What the kernel would answer with this pid version of the starter.
    private static func info(_ version: UInt32, size: Int = 56) -> Data {
        var info = Data(count: size)
        withUnsafeBytes(of: version) { info.replaceSubrange(36..<40, with: $0) }
        return info
    }

    private func result(_ proof: StagePeer.Proof) -> String {
        switch proof {
        case .proven: "proven"
        case .foreign: "foreign"
        case .oldMacOS: "old macOS"
        }
    }

    func testTheParentMustBeTheProgramThatStartedUs() throws {
        let pipe = try pair().helper, token = try XCTUnwrap(PortKeeper.systemPeerToken(pipe))
        let mine = token.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) }
        XCTAssertNotEqual(mine, 0)
        let rows: [(String, Data?, String)] = [
            ("the same version", Self.info(mine), "proven"),
            ("it became another program", Self.info(mine &+ 1), "foreign"),
            ("it was another program", Self.info(mine &- 1), "foreign"),
            ("before macOS 15.4", Self.info(0), "old macOS"),
            ("too short", Self.info(mine, size: 52), "foreign"),
            ("too long", Self.info(mine, size: 64), "foreign"),
            ("0 in a wrong size", Self.info(0, size: 64), "foreign"),
            ("an empty answer", Data(), "foreign"),
            ("an error", nil, "foreign"),
        ]
        for (what, info, want) in rows {
            XCTAssertEqual(result(peer { $0.starter = { info } }.check(pipe)), want, what)
            XCTAssertEqual(result(peer { $0.starter = { info }; $0.skipsSignature = true }.check(pipe)), want, "--any-parent skips the signature only: \(what)")
        }
        XCTAssertEqual(result(peer { $0.starter = { Self.info(0) }; $0.signed = { _, _, _ in false } }.check(pipe)), "foreign", "a foreign one hears no more")
        XCTAssertEqual(result(peer().check(pipe)), "proven", "the other side is not our parent")
    }

    func testOnlyAHelperLooksAtItsStart() {
        XCTAssertTrue(StagePeer.parent().starter != nil)
        XCTAssertTrue(StagePeer.parent(identifier: "ProsperMemoryTool").starter != nil)
        XCTAssertTrue(StagePeer.child(4711).starter == nil)
        XCTAssertEqual(StagePeer.parent().starter?()?.count, 56, "this macOS answers as the comment says")
    }

    // MARK: Last words

    func testOfAProcessThatIsGoneOnlyLastWordsCount() throws {
        let ready = StageMessage.ready(StageReady(display: 7, width: 1, height: 1)), failed = StageMessage.failed("No.")
        let rows: [([StageMessage], [StageMessage])] = [
            ([ready], []), ([failed], [failed]), ([.stopped], [.stopped]), ([ready, failed], [failed]), ([.ask, .hello(serial: 1), .stop], []),
        ]
        for (said, want) in rows {
            for isGone in [true, false] {
                let ends = try XCTUnwrap(StagePipe.pair())
                defer { close(ends.prosper); if !isGone { close(ends.helper) } }
                let proven = try XCTUnwrap(peer().prove(ends.prosper))
                for m in said { XCTAssertTrue(StagePipe.send(m, to: ends.helper)) }
                if isGone { close(ends.helper) }
                guard case .bytes(let bytes) = StagePipe.receive(ends.prosper) else { return XCTFail("nothing came") }
                var decoder = StageDecoder(), got: [StageMessage] = []
                XCTAssertTrue(proven.hand(bytes, from: ends.prosper, to: &decoder))
                while let m = try decoder.next() { got.append(m) }
                XCTAssertEqual(got, isGone ? want : said, "gone: \(isGone)")
            }
        }
    }

    /// The helper says its last two things and ends while the first is being looked at.
    func testLastWordsThatCameAfterTheReadCountToo() throws {
        let left = StageMessage.news(.left(windows: 1)), ready = StageMessage.ready(StageReady(display: 7, width: 1, height: 1))
        let late = StageMessage.news(.openedLate(4))
        for isGone in [true, false] {
            let ends = try XCTUnwrap(StagePipe.pair()), isLater = Flag()
            defer { close(ends.prosper); if !isGone { close(ends.helper) } }
            let proven = try XCTUnwrap(peer { $0.token = { isLater.now ? nil : PortKeeper.systemPeerToken($0) } }.prove(ends.prosper))
            XCTAssertTrue(StagePipe.send(left, to: ends.helper))
            guard case .bytes(let bytes) = StagePipe.receive(ends.prosper) else { return XCTFail("nothing came") }
            for m in [ready, late, .stopped] { XCTAssertTrue(StagePipe.send(m, to: ends.helper)) }
            isLater.now = true
            if isGone { close(ends.helper) }
            var decoder = StageDecoder(), got: [StageMessage] = []
            XCTAssertEqual(proven.hand(bytes, from: ends.prosper, to: &decoder), isGone, "without a token and with its end open it is somebody else's")
            while let m = try decoder.next() { got.append(m) }
            XCTAssertEqual(got, isGone ? [left, late, .stopped] : [])
        }
    }

    /// Somebody else holds the other end and writes without a pause.
    func testAFloodIsNoLastWord() throws {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            var now: Int { lock.withLock { n } }
            func add(_ more: Int) { lock.withLock { n += more } }
        }
        let ends = try XCTUnwrap(StagePipe.pair()), room = Int(StageWire.room), written = Count(), ended = expectation(description: "the writer")
        let chunk = [UInt8](repeating: 0, count: 16_384), helper = ends.helper
        XCTAssertEqual(fcntl(helper, F_SETFL, 0), 0, "this one waits for room")
        DispatchQueue.global().async {
            while written.now < 128 * room {   // 8 MB, then it closes its end, which alone would make them last words
                let n = Darwin.send(helper, chunk, chunk.count, 0)
                guard n > 0 else { break }
                written.add(n)
            }
            close(helper)
            ended.fulfill()
        }
        let start = ContinuousClock.now
        XCTAssertTrue(StagePipe.rest(ends.prosper, within: 5000) == nil)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertLessThan(written.now, 8 * room, "what was kept and what lies in the pipe")
        close(ends.prosper)   // the writer has an error now
        wait(for: [ended], timeout: 10)
    }

    func testAsMuchAsThePipeHoldsIsNoFlood() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper) }
        let chunk = [UInt8](repeating: 0, count: StageWire.longest)
        var sent = 0, n = 0
        repeat { n = Darwin.send(ends.helper, chunk, chunk.count, 0); sent += max(0, n) } while n > 0
        close(ends.helper)
        XCTAssertGreaterThan(sent, 8 * StageWire.longest)
        XCTAssertEqual(StagePipe.rest(ends.prosper)?.count, sent)
    }

    /// The other end does not read any more.
    func testASendIntoAFullPipeComesBack() throws {
        for isHelper in [false, true] {
            let ends = try XCTUnwrap(StagePipe.pair()), fd = isHelper ? ends.helper : ends.prosper, done = expectation(description: "a send that failed")
            DispatchQueue.global().async {
                let long = StageMessage.failed(String(repeating: "x", count: 500))
                for _ in 0..<1000 where !StagePipe.send(long, to: fd) { return done.fulfill() }
            }
            wait(for: [done], timeout: 10)
            close(isHelper ? ends.prosper : ends.helper)   // frees one that waits
            close(fd)
        }
    }

    func testAByteLateInTheWaitDoesNotMakeItLonger() throws {
        let ends = try pair(), start = ContinuousClock.now
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.9) { [helper = ends.helper] in _ = StagePipe.send(.stopped, to: helper) }
        XCTAssertTrue(StagePipe.rest(ends.prosper, within: 1000) == nil, "its other end is open")
        let took = ContinuousClock.now - start
        XCTAssertGreaterThan(took, .milliseconds(950))
        XCTAssertLessThan(took, .milliseconds(1700), "a wait that begins anew takes 1.9 s")
    }

    func testNothingOfAnotherProcessIsHandedOn() throws {
        let ends = try pair(), isLater = Flag()
        let proven = try XCTUnwrap(peer {
            $0.token = { let t = PortKeeper.systemPeerToken($0); return isLater.now ? Self.changed(t, value: 7) : t }
        }.prove(ends.helper))
        isLater.now = true
        var decoder = StageDecoder()
        XCTAssertFalse(proven.hand(StageWire.frame(.stopped), from: ends.helper, to: &decoder))
        XCTAssertTrue(decoder.isEmpty)
    }

    // MARK: Real processes

    /// A foreign program: starts the helper with its end of the pipe; the helper runs only after what follows. Its number
    /// goes to stdout. The cases:
    /// early: writes hello, then becomes /bin/sleep.
    /// child: stays what it is, so the helper asks; another child writes the hello.
    /// print: becomes /bin/dd with the pipe as its standard output. Another child holds the helper, writes the hello and lets
    /// dd print, so that dd was the last to use the pipe. That child always lets the helper go on, also when its time is over.
    private static let swap = #"""
    use POSIX; $^F = 255; $SIG{PIPE} = "IGNORE"; my ($helper, $case) = @ARGV; my $hello = pack("C*", 0, 0, 0, 6, 2, 1, 0, 0, 0, 9);
    open(S, "+<&=", 0) or die; pipe(R, W); fcntl(W, F_SETFD, FD_CLOEXEC); pipe(GO, LET);
    my $h = fork();
    if (!$h) {
      close W; close GO; close LET; sysread(R, my $x, 1);
      POSIX::dup2(2, 3); open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null");
      exec $helper, "--fake-display", "--any-parent"; POSIX::_exit(99);
    }
    if ($case ne "early" && !fork()) {
      close W; close GO; close STDOUT; close STDERR; $SIG{ALRM} = sub { kill CONT => $h; POSIX::_exit(1) }; alarm 10;
      my $ask = ""; vec($ask, 0, 1) = 1;   # wait for the ask, or for the helper's end, without touching the pipe
      select($ask, undef, undef, 8); recv(S, my $x, 1, 0x82);
      if (length $x) {
        kill STOP => $h if $case eq "print";
        send(S, $hello, 0);
        if ($case eq "print") { syswrite(LET, "x"); select(undef, undef, undef, 0.3); kill CONT => $h; }
      }
      sleep 3; POSIX::_exit(0);
    }
    # The kernel names who used this end last: that must be us, not the test. No number is printed when hello was not sent.
    if ($case eq "early") { defined send(S, $hello, 0) or die; } else { recv(S, my $x, 1, 0x82); }
    $| = 1; print "$h\n"; open(STDERR, ">", "/dev/null");
    if ($case eq "child") { close W; sleep 20; exit; }
    if ($case eq "print") { close LET; POSIX::dup2(0, 1); POSIX::dup2(fileno(GO), 0); exec "/bin/dd", "bs=1"; }
    exec "/bin/sleep", "20";
    """#

    private static func info(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, size) == size ? info : nil
    }

    /// The helper's exit code and what it said to a foreign program, as `swap` says.
    private func helperOf(_ kind: String) throws -> (code: Int32?, said: [StageMessage]) {
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperAppStage")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path), "no ProsperAppStage in the build folder")
        let ends = try XCTUnwrap(StagePipe.pair()), out = Pipe(), parent = Process()
        defer { close(ends.prosper) }
        parent.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        parent.arguments = ["-e", Self.swap, helper.path, kind]
        parent.standardInput = FileHandle(fileDescriptor: ends.prosper, closeOnDealloc: false)
        parent.standardError = FileHandle(fileDescriptor: ends.helper, closeOnDealloc: false)
        parent.standardOutput = out
        do { try parent.run() } catch { close(ends.helper); throw error }
        close(ends.helper)
        defer { parent.terminate(); parent.waitUntilExit() }
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        let pid = try XCTUnwrap(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)), "the helper's number: \(line)")

        // Also when this row fails: a helper that is held or still runs goes on and is ended, if it is surely still the same.
        let first = Self.info(of: pid)
        defer {
            if let first, let last = Self.info(of: pid), last.pbi_status != 5, last.pbi_start_tvsec == first.pbi_start_tvsec,
               last.pbi_start_tvusec == first.pbi_start_tvusec {
                kill(pid, SIGCONT)
                kill(pid, SIGKILL)
            }
        }

        // Its parent never asks for its end, so it stays listed as ended, with its exit code.
        var code: Int32?
        let end = Date(timeIntervalSinceNow: 10)
        while code == nil, Date() < end {
            if let info = Self.info(of: pid), info.pbi_status == 5 {   // SZOMB
                XCTAssertEqual(info.pbi_ppid, UInt32(parent.processIdentifier))
                code = Int32(info.pbi_xstatus >> 8)
            } else {
                usleep(20_000)
            }
        }
        var decoder = StageDecoder(), said: [StageMessage] = []
        if case .bytes(let bytes) = StagePipe.receive(ends.prosper) { decoder.push(bytes) }
        while let m = try decoder.next() { said.append(m) }
        return (code, said)
    }

    func testAParentThatWroteAndThenBecameAnotherProgramIsForeign() throws {
        let got = try helperOf("early")
        XCTAssertEqual(got.code, StageExit.foreign.rawValue)
        XCTAssertEqual(got.said, [], "it did not even ask, and made no display")
    }

    func testAnotherChildThatWritesLaterIsForeign() throws {
        let got = try helperOf("child")
        XCTAssertEqual(got.code, StageExit.foreign.rawValue)
        XCTAssertEqual(got.said, [.ask], "its parent was proven; no ready, so no display")
    }

    /// Without step 0 the helper takes this hello and says ready.
    func testAParentThatBecameAnotherProgramAndPrintsAfterAnothersHelloIsForeign() throws {
        let got = try helperOf("print")
        XCTAssertEqual(got.said, [], "it did not even ask, and made no display")
        XCTAssertEqual(got.code, StageExit.foreign.rawValue)
    }
}
