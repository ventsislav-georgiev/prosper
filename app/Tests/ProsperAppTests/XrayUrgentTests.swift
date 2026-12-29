import Darwin
import Foundation
import os
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2870: what a person waits for in the X-ray (a follow's first state, a shown tab's first fill) runs at .userInitiated,
/// everything after it and every poll at .utility. Each row reads the QoS class (or the kernel's priority) inside the
/// work itself; none measures time. No dch, no window; one row runs a /bin/sh fixture, as XrayFollowTests does.
@MainActor
final class XrayUrgentTests: XCTestCase {
    typealias F = XrayFollowTests
    typealias L = XrayLocalReaderTests
    static let up = QOS_CLASS_USER_INITIATED, low = QOS_CLASS_UTILITY

    @MainActor final class Waits { var waits: @Sendable () -> Bool = { false } }

    /// A follow over the fake stream, its takes on its queue; `waits` is what the product's reader would ask.
    func withFollow(users: Int, _ body: (F.Fake, XrayFollow, @escaping @Sendable () -> Bool) async -> Void) async {
        let (follow, offMain) = (XrayPanels.follow, XrayFollow.buildOffMain)
        defer { (XrayPanels.follow, XrayFollow.buildOffMain) = (follow, offMain) }
        let fake = F.Fake()
        let held = Waits()
        XrayFollow.buildOffMain = { true }
        XrayPanels.follow = { path, args, env, lines, ended in
            held.waits = XrayPanels.followWaits.get()
            return fake.follow(path, args, env, lines, ended)
        }
        let f = XrayFollow(target: F.target("api"))
        f.users = users
        f.start("/fake/dch")
        await body(fake, f, held.waits)
        f.stop()
    }

    /// One batch, and the QoS its take ran at.
    func take(_ fake: F.Fake, _ f: XrayFollow, _ line: String) async -> qos_class_t? {
        let n = f.takeQoS.count
        fake.send(1, line)
        await L().until { f.takeQoS.count > n }
        XCTAssertEqual(f.takeQoS.count, n + 1)
        return f.takeQoS.last
    }

    /// The first take is raised, a later one is not; a reset and its snapshot are, the one after them is not. The reader's
    /// question goes the same way.
    func testAFollowIsRaisedUntilItsFirstStateAndAgainAfterAReset() async {
        await withFollow(users: 1) { fake, f, waits in
            XCTAssertTrue(waits(), "from the start")
            var q = await take(fake, f, F.snapshot())
            XCTAssertEqual(q, Self.up, "the first take")
            XCTAssertFalse(waits(), "its state is on screen")
            q = await take(fake, f, F.chapter7)
            XCTAssertEqual(q, Self.low, "a later one")
            q = await take(fake, f, F.reset)
            XCTAssertEqual(q, Self.up, "the reset")
            XCTAssertTrue(waits(), "the reset's empty state is no answer")
            q = await take(fake, f, F.snapshot())
            XCTAssertEqual(q, Self.up, "the snapshot after it")
            XCTAssertFalse(waits())
            q = await take(fake, f, F.chapter7)
            XCTAssertEqual(q, Self.low, "and the next is not")
        }
    }

    /// Nobody holds the follow: never raised, also not by a reset; held again, a reset is waited for.
    func testAFollowNobodyLooksAtIsNeverRaised() async {
        await withFollow(users: 0) { fake, f, waits in
            var q = await take(fake, f, F.snapshot())
            XCTAssertEqual(q, Self.low)
            q = await take(fake, f, F.reset)
            XCTAssertEqual(q, Self.low)
            XCTAssertFalse(waits())
            f.users = 1
            XCTAssertTrue(waits(), "someone looks while its snapshot is still to come")
            q = await take(fake, f, F.snapshot())
            XCTAssertEqual(q, Self.up)
        }
    }

    /// A reset and its snapshot that come while a delta waits for its drain: the take that has them is raised, and every
    /// line is taken once.
    func testAResetIsRaisedAlsoBehindAWaitingDelta() async {
        await withFollow(users: 1) { fake, f, waits in
            _ = await take(fake, f, F.snapshot())
            fake.send(1, F.chapter7)
            fake.send(1, F.reset)
            fake.send(1, F.snapshot())
            await L().until { f.decoded == 4 && !waits() }
            XCTAssertEqual(f.decoded, 4, "the four lines, each once")
            XCTAssertEqual(f.takeQoS.last, Self.up)
            XCTAssertFalse(waits())
        }
    }

    /// The raised drain takes a scheduled one's place: one drain per wait, no line lost.
    func testARaisedDrainReplacesTheScheduledOne() {
        let p = XrayPendingLines(), a = Data("a".utf8), b = Data("b".utf8), c = Data("c".utf8)
        XCTAssertEqual(p.add([a], asked: 1, raise: false), 1)
        XCTAssertNil(p.add([b], asked: 1, raise: false), "joins it")
        XCTAssertEqual(p.add([c], asked: 2, raise: true), 2)
        XCTAssertTrue(p.take(turn: 1) == nil, "the one it replaced takes nothing")
        XCTAssertEqual(p.delay(), 0, "and is no drain")
        let d = p.take(turn: 2)
        XCTAssertEqual(d?.lines, [a, b, c])
        XCTAssertEqual(d?.asked, 2)
        XCTAssertNil(p.add([], asked: 2, raise: true))
    }

    /// Only dch's own reset line is one: not a ref that names it, not another schema.
    func testOnlyAResetLineIsAReset() {
        func reset(_ s: String...) -> Bool { XrayFirstAnswer.reset(s.map { Data($0.utf8) }) }
        XCTAssertTrue(reset(F.chapter7, F.reset))
        XCTAssertFalse(reset(#"{"schema":1,"ref":{"key":"\"reset\"","count":1}}"#, F.chapter7))
        XCTAssertFalse(reset(#"{"schema":2,"reset":{}}"#))
        XCTAssertFalse(reset())
    }

    /// The follow's reader thread: raised while the first state is waited for, down for the next read, up again after.
    func testTheReaderGoesDownAndUpWithTheWait() async throws {
        let dir = tempDir("xray-urgent-stream"), script = dir.appendingPathComponent("fake-follow.sh")
        try """
        wait_for() { i=0; while [ ! -e "$D/$1" ] && [ $i -lt 200 ]; do /bin/sleep 0.05; i=$((i+1)); done; }
        echo one; wait_for 1; echo two; wait_for 2; echo three

        """.write(to: script, atomically: true, encoding: .utf8)
        let waits = OSAllocatedUnfairLock(initialState: true), seen = OSAllocatedUnfairLock(initialState: [UInt32]())
        let status: Int32 = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: XrayPanels.streamLines(XrayChild(), "/bin/sh", [script.path], ["D": dir.path], waits: { waits.withLock { $0 } }) { _ in
                    let n = seen.withLock { $0.append(qos_class_self().rawValue); return $0.count }
                    waits.withLock { $0 = n == 2 }   // the first lands; a reset comes with the second
                    FileManager.default.createFile(atPath: dir.appendingPathComponent("\(n)").path, contents: nil)
                })
            }
        }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(seen.withLock { $0 }, [Self.up, Self.low, Self.up].map(\.rawValue))
    }

    /// A read of its own process: raised for a shown tab's first fill only.
    func testOnlyAShownTabsFirstFillRunsRaised() async {
        for (shown, first) in [(true, true), (true, false), (false, true), (false, false)] {
            let r = await XrayReads.shown.withValue(shown) {
                await XrayReads.firstFill.withValue(first) { await XrayPanels.offMain { (Int32(bitPattern: qos_class_self().rawValue), Data()) } }
            }
            XCTAssertEqual(r.status, Int32(bitPattern: (shown && first ? Self.up : Self.low).rawValue), "shown \(shown), first \(first)")
        }
    }

    /// The kernel's base priority of a thread (a QoS override shows there, not in qos_class_self).
    nonisolated static func priority(_ t: pthread_t) -> Int32 {
        var i = thread_extended_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &i) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                thread_info(pthread_mach_thread_np(t), thread_flavor_t(THREAD_EXTENDED_INFO), $0, &n)
            }
        }
        return r == KERN_SUCCESS ? i.pth_priority : -1
    }

    /// The local reader's thread, standing in the pipe: raised where it stands, down again, and a line read while a
    /// person waits is raised from its start.
    func testAStandingReadIsRaisedAndLowered() async throws {
        let dch = XrayReaderPipeTests.FakeDch(), p = dch.child()
        var line = Task { await p.nextLine() }
        await L().until { p.reader != nil }
        let t = try XCTUnwrap(p.reader), low = Self.priority(t)
        // What a thread that began so has here: more than `low`, but the same where the whole process is held down, as on
        // GitHub's Macs (`taskpolicy -c utility` does it here).
        let up = await withCheckedContinuation { c in DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: Self.priority(pthread_self())) } }
        XCTAssertGreaterThanOrEqual(up, low)
        if up == low { print("#2870: this process is held down, no thread can be raised in it") }
        p.raise(true)
        XCTAssertEqual(Self.priority(t), up)
        p.raise(false)
        XCTAssertEqual(Self.priority(t), low)
        p.raise(true)
        dch.say("one\n")
        var got = await line.value
        XCTAssertEqual(got, Data("one".utf8))
        XCTAssertTrue(p.reader == nil, "no thread is kept between lines")
        line = Task { await p.nextLine() }
        await L().until { p.reader != nil }
        XCTAssertEqual(Self.priority(try XCTUnwrap(p.reader)), up)
        dch.say("two\n")
        got = await line.value
        XCTAssertEqual(got, Data("two".utf8))
        p.raise(false)
        line = Task { await p.nextLine() }
        await L().until { p.reader != nil }
        XCTAssertEqual(Self.priority(try XCTUnwrap(p.reader)), low, "a poll's line")
        dch.exit()
        got = await line.value
        XCTAssertTrue(got == nil)
    }

    /// The fake reader, each `raise` recorded.
    final class Child: XrayRequestChild, @unchecked Sendable {
        let c = L.LocalChild { _, _ in nil }
        private let lock = NSLock()
        private var _raises: [Bool] = []
        var raises: [Bool] { lock.withLock { _raises } }
        func raise(_ on: Bool) { lock.withLock { _raises.append(on) } }
        func write(_ line: Data) { c.write(line) }
        func nextLine() async -> Data? { await c.nextLine() }
        func closeInput() { c.closeInput() }
        func terminate() { c.terminate() }
        func answer(_ argv: [String]) { if let n = c.req(argv) { L.answer(n, []).forEach(c.push) } }
    }

    func ask(_ r: XrayLocalReader, _ argv: [String], shown: Bool, first: Bool) -> Task<Int32?, Never> {
        Task { await XrayReads.shown.withValue(shown) { await XrayReads.firstFill.withValue(first) { await r.ask(L.path, argv, [:])?.status } } }
    }

    /// The local reader is raised from a shown tab's first ask to its end or its cancel, and by no other ask.
    func testTheLocalReaderIsRaisedForAShownTabsFirstFill() async {
        let child = Child(), r = XrayLocalReader(spawn: { _, _, _ in child })
        let tasks = ["api", "--tasks", "--json"], memory = ["api", "--memory", "--json"], poll = ["api", "--questions", "--json"]
        let a = ask(r, tasks, shown: true, first: true)
        await L().until { child.c.writes.count == 1 }
        XCTAssertEqual(child.raises, [true, false, true], "its start, then its ask")
        let b = ask(r, poll, shown: true, first: false)
        await L().until { child.c.writes.count == 2 }
        XCTAssertEqual(child.raises.last, true, "a poll beside it lowers nothing")
        child.answer(tasks)
        var s = await a.value
        XCTAssertEqual(s, 0)
        XCTAssertEqual(child.raises.last, false, "the poll alone")
        let gone = ask(r, memory, shown: true, first: true)
        await L().until { child.raises.last == true }
        XCTAssertEqual(child.raises.last, true)
        gone.cancel()
        s = await gone.value
        XCTAssertEqual(s, -1)
        XCTAssertEqual(child.raises.last, false, "given up")
        child.answer(poll)
        s = await b.value
        XCTAssertEqual(s, 0)

        let quiet = Child(), q = XrayLocalReader(spawn: { _, _, _ in quiet })
        let hidden = ask(q, tasks, shown: false, first: true)
        await L().until { quiet.c.writes.count == 1 }
        quiet.answer(tasks)
        s = await hidden.value
        XCTAssertEqual(s, 0)
        XCTAssertFalse(quiet.raises.contains(true), "a tab nobody looks at")
    }

    /// A remote target's warm line, the same: its start and its request, then down.
    func testAWarmLineIsRaisedForAShownTabsFirstFill() async {
        for urgent in [true, false] {
            let child = Child(), line = XrayRequestLine(name: "api", spawn: { _, _, _ in child })
            let t = Task { await XrayReads.shown.withValue(true) { await XrayReads.firstFill.withValue(urgent) { await line.request(L.path, ["--tasks"], [:])?.status } } }
            await L().until { child.c.writes.count == 1 }
            child.answer(["--tasks"])
            let s = await t.value
            XCTAssertEqual(s, 0)
            XCTAssertEqual(child.raises, urgent ? [true, true, false] : [false, false])
        }
    }
}
