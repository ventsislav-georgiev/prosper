import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2552: the product's reader child (XrayRequestProcess, XrayRequests.swift) over real pipes, with no process: the row
/// plays dch on the other ends, writing the bytes dch writes when dch writes them. dch writes its ready line at once and
/// then waits on stdin with its stdout open (dch.c xr_requests_local, remote.c rq_ready / rq_put), so the dial must
/// read that line as soon as it is there, not when the dial's watchdog ends dch (xray.reader.start p50 10.0 s on
/// 2.197.0: FileHandle.read(upToCount: 64 KiB) on a pipe returns only with the whole count or at EOF).
/// No dch, no process, no window. Each fake's stdout is ended at `Self.backstop` whatever happens, so a row that reads
/// too late fails on its clock instead of hanging.
final class XrayReaderPipeTests: XCTestCase {
    /// dch's first lines, byte for byte (dch.c:26505; remote.c:3885-3898 with a hello that lists one op).
    static let localReady = #"{"schema":1,"ready":{"local":true}}"# + "\n"
    static let remoteReady = #"{"schema":1,"ready":{"ops":["ctl-cancel"]}}"# + "\n"
    static let path = "/fake/dch"
    /// The fake dch's stdout ends by then at the latest (an unread ready line comes out at EOF).
    static let backstop: TimeInterval = 3

    /// dch's ends of the two pipes, and the child the product reads them through.
    final class FakeDch: @unchecked Sendable {
        let stdin = Pipe(), stdout = Pipe()
        private let lock = NSLock()
        private var outClosed = false, _terminated = 0
        var terminated: Int { lock.withLock { _terminated } }

        init() {
            DispatchQueue.global().asyncAfter(deadline: .now() + XrayReaderPipeTests.backstop) { [weak self] in self?.exit() }
        }

        /// The product's child over these pipes; its terminate ends dch's stdout, as SIGTERM would.
        func child() -> XrayRequestProcess {
            XrayRequestProcess(input: stdin, output: stdout, ended: { [weak self] in
                guard let self else { return }
                self.lock.withLock { self._terminated += 1 }
                self.exit()
            })
        }

        func say(_ s: String) {
            lock.withLock {
                guard !outClosed else { return }
                try? stdout.fileHandleForWriting.write(contentsOf: Data(s.utf8))
            }
        }

        /// dch's stdout ends (it exited).
        func exit() {
            lock.withLock {
                guard !outClosed else { return }
                outClosed = true
                try? stdout.fileHandleForWriting.close()
            }
        }

        /// The next line the product wrote to dch's stdin, as JSON; nil at its EOF.
        func nextAsk() -> [String: Any]? {
            let fd = stdin.fileHandleForReading.fileDescriptor
            var line = Data(), b: UInt8 = 0
            while Darwin.read(fd, &b, 1) == 1 {
                if b == 0x0A { return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:] }
                line.append(b)
            }
            return nil
        }

        /// dch answering each ask with one line `text` and exit 0, until stdin ends; then its stdout ends.
        func answer(_ text: String) {
            DispatchQueue.global().async { [self] in
                while let o = nextAsk() {
                    guard let n = o["req"] as? Int else { continue }
                    say(#"{"req":\#(n),"line":"\#(text)"}"# + "\n" + #"{"req":\#(n),"exit":0}"# + "\n")
                }
                exit()
            }
        }
    }

    /// A spawn that hands out `fake`'s child; `ready`: dch's first line, written at the spawn (nil: dch never writes).
    static func spawn(_ fake: FakeDch, ready: String?) -> XrayRequests.Spawn {
        { _, _, _ in
            let c = fake.child()
            if let ready { fake.say(ready) }
            return c
        }
    }

    static func since(_ t: Date) -> TimeInterval { Date().timeIntervalSince(t) }

    /// The local dial (XrayLocalReader.open) on dch's ready line, the watchdog at its product 10 s: the child is up well
    /// under a second and was not ended. Red with the 64 KiB read (the line comes at the backstop's EOF, 3 s).
    func testLocalDialReadsTheReadyLineAtOnce() async {
        let fake = FakeDch()
        defer { fake.exit() }
        let t = Date()
        let c = await XrayLocalReader.open(Self.spawn(fake, ready: Self.localReady), Self.path, [:], 10)
        let took = Self.since(t)
        XCTAssertTrue(c != nil, "the ready line is local:true")
        XCTAssertLessThan(took, 1, "the ready line is read when dch writes it, not at the watchdog or EOF")
        XCTAssertEqual(fake.terminated, 0)
        c?.closeInput()
    }

    /// A whole local ask through the pipes: dial, ask, the pump routes dch's answer; all under a second.
    func testLocalAskAnswersThroughThePipes() async {
        let fake = FakeDch()
        defer { fake.exit() }
        fake.answer("q")
        let reader = XrayLocalReader(spawn: Self.spawn(fake, ready: Self.localReady), timeout: 10)
        let t = Date()
        let r = await reader.ask(Self.path, ["api", "--questions", "--json"], [:])
        let took = Self.since(t)
        XCTAssertEqual(r?.status, 0)
        XCTAssertEqual(r.map { String(decoding: $0.out, as: UTF8.self) }, "q\n")
        XCTAssertLessThan(took, 1)
        let dials = await reader.dials, failed = await reader.failed
        XCTAssertEqual(dials, 1)
        XCTAssertFalse(failed)
        await reader.close()
    }

    /// The per-session dial (XrayRequestLine) on dch's remote ready line, then one request: answered under a second, no
    /// start failure.
    func testSessionDialReadsTheReadyLineAtOnce() async {
        let fake = FakeDch()
        defer { fake.exit() }
        fake.answer("x")
        let line = XrayRequestLine(name: "host:api", spawn: Self.spawn(fake, ready: Self.remoteReady), timeout: 10)
        let t = Date()
        let r = await line.request(Self.path, ["--json"], [:])
        let took = Self.since(t)
        XCTAssertEqual(r?.status, 0)
        XCTAssertEqual(r.map { String(decoding: $0.out, as: UTF8.self) }, "x\n")
        XCTAssertLessThan(took, 1)
        let failures = await line.startFailures
        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertEqual(fake.terminated, 0)
        await line.close()
    }

    /// A dch that never writes still ends at the local dial's watchdog: no child, the child ended, at the timeout.
    func testLocalDialThatNeverWritesEndsAtTheWatchdog() async {
        let fake = FakeDch()
        defer { fake.exit() }
        let t = Date()
        let c = await XrayLocalReader.open(Self.spawn(fake, ready: nil), Self.path, [:], 0.3)
        let took = Self.since(t)
        XCTAssertTrue(c == nil)
        XCTAssertGreaterThanOrEqual(took, 0.3)
        XCTAssertLessThan(took, 2, "ended by the watchdog, not the backstop")
        XCTAssertGreaterThanOrEqual(fake.terminated, 1)
    }

    /// The same at the per-session dial: the request runs cold (nil), its start failure -1.
    func testSessionDialThatNeverWritesEndsAtTheWatchdog() async {
        let fake = FakeDch()
        defer { fake.exit() }
        let line = XrayRequestLine(name: "host:api", spawn: Self.spawn(fake, ready: nil), timeout: 0.3)
        let t = Date()
        let r = await line.request(Self.path, ["--json"], [:])
        let took = Self.since(t)
        XCTAssertTrue(r == nil)
        XCTAssertGreaterThanOrEqual(took, 0.3)
        XCTAssertLessThan(took, 2, "ended by the watchdog, not the backstop")
        let failures = await line.startFailures
        XCTAssertEqual(failures, [-1])
        XCTAssertGreaterThanOrEqual(fake.terminated, 1)
    }

    /// The line split: a line cut across two writes is one line; two lines in one write are two, the second cut across
    /// writes too; each without its newline; EOF ends it.
    func testLinesSplitAcrossAndWithinReads() async {
        let fake = FakeDch()
        defer { fake.exit() }
        let c = fake.child()
        let ready = Self.localReady
        let cut = ready.index(ready.startIndex, offsetBy: 12)
        fake.say(String(ready[..<cut]))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            fake.say(String(ready[cut...]) + #"{"req":1,"line":"a"}"# + "\n" + #"{"req":1,"ex"#)
            fake.say(#"it":0}"# + "\n")
            fake.exit()
        }
        var got: [String] = []
        while let l = await c.nextLine() { got.append(String(decoding: l, as: UTF8.self)) }
        XCTAssertEqual(got, [String(ready.dropLast()), #"{"req":1,"line":"a"}"#, #"{"req":1,"exit":0}"#])
    }

    /// The read itself: a pipe's bytes come back as soon as they are there (fewer than chunkSize, its writer still
    /// open); a closed fd reads empty, not a wait.
    func testChunkReturnsWhatThePipeHolds() {
        let fake = FakeDch()
        defer { fake.exit() }
        fake.say(Self.localReady)
        let t = Date()
        let d = XrayRequestProcess.chunk(fake.stdout.fileHandleForReading.fileDescriptor)
        XCTAssertEqual(String(decoding: d, as: UTF8.self), Self.localReady)
        XCTAssertLessThan(Self.since(t), 1)
        XCTAssertTrue(XrayRequestProcess.chunk(-1).isEmpty)
    }
}
