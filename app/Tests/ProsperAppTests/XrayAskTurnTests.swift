import Combine
import Foundation
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2870: what a tab's ask waits for before dch starts on it, and what its follow's first rows wait for. A fake dch reader
/// that queues as dch's own (dch.c xr_requests_local: 8 asks at once, the rest unread in its stdin, no cancel) and the
/// follow seam. No dch, no process, no window.
@MainActor
final class XrayAskTurnTests: XCTestCase {
    typealias L = XrayLocalReaderTests

    /// dch's local reader: `started` in order, 8 at once; `endOne` answers the oldest one running.
    final class Dch: @unchecked Sendable {
        private let lock = NSLock()
        private var stdin: [(n: Int, argv: [String])] = [], running: [(n: Int, argv: [String])] = [], _started: [[String]] = []
        weak var child: L.LocalChild?
        var started: [[String]] { lock.withLock { _started } }
        var unread: Int { lock.withLock { stdin.count } }

        func ask(_ n: Int, _ argv: [String]) {
            lock.withLock { stdin.append((n, argv)); fill() }
        }
        private func fill() {   // under the lock
            while running.count < 8, !stdin.isEmpty {
                let a = stdin.removeFirst()
                running.append(a); _started.append(a.argv)
            }
        }
        func endOne() {
            let n = lock.withLock { () -> Int? in
                guard !running.isEmpty else { return nil }
                let n = running.removeFirst().n
                fill()
                return n
            }
            if let n { L.answer(n, [#"{"n":\#(n)}"#]).forEach { child?.push($0) } }
        }
    }

    private var probed: DchCommand.Binary?
    override func setUp() {
        probed = XrayPanels.probed
        XrayPanels.probed = DchCommand.Binary(path: L.path, version: [1, 280, 0])
    }
    override func tearDown() { XrayPanels.probed = probed }

    func reader() -> (Dch, XrayRequests, L.Spawns) {
        let dch = Dch()
        let spawns = L.Spawns {
            let c = L.LocalChild { n, argv in dch.ask(n, argv); return nil }
            dch.child = c
            return c
        }
        let r = XrayRequests()
        r.spawn = spawns.spawn
        r.shimmed = { false }
        return (dch, r, spawns)
    }

    /// One ask of session `s` as a first fill.
    func ask(_ r: XrayRequests, _ s: String, _ flag: String = "--tasks") -> Task<Int32, Never> {
        let run = r.run(for: XrayTarget(name: s, dir: "/tmp/dch-test"), cold: { _, _, _ in (99, Data()) })
        return Task { await XrayPanels.firstFill.withValue(true) { await run(L.path, ["--xray", s, flag, "--json"], [:]).status } }
    }

    func settle() async { try? await Task.sleep(nanoseconds: 50_000_000) }

    /// Eight asks run in dch, for a session left since (cancelled); four more of a second one left too; then the shown
    /// session's ask. The next place dch frees is the shown one's: of the four, none was sent. Red at base: a cancelled
    /// ask gave its slot back at once, so all twelve went to dch's stdin and the shown ask was the fifth to start.
    func testAnAskNobodyWaitsForStandsBeforeNoShownOne() async {
        let (dch, r, _) = reader()
        let gone = (0..<8).map { ask(r, "gone\($0)") }
        await L().until { dch.started.count == 8 }
        gone.forEach { $0.cancel() }
        for t in gone { let s = await t.value; XCTAssertEqual(s, -1, "its caller is told at once") }
        let left = (0..<4).map { ask(r, "left\($0)") }
        await settle()
        left.forEach { $0.cancel() }
        for t in left { let s = await t.value; XCTAssertEqual(s, -1) }
        let shown = ask(r, "shown")
        await settle()
        var ends = 0
        while ends < 12, !dch.started.contains(["shown", "--tasks", "--json"]) { dch.endOne(); ends += 1; await settle() }
        XCTAssertEqual(ends, 1, "places dch had to free before the shown ask started")
        XCTAssertFalse(dch.started.contains { $0.first?.hasPrefix("left") == true }, "never sent")
        for _ in 0..<8 { dch.endOne() }
        let s = await shown.value
        XCTAssertEqual(s, 0)
    }

    /// A follow whose next lines come before its first rows landed: the first state is the snapshot's own, not the last
    /// of the twenty takes after it. Red at base: a build lands only when no newer take has begun, so the first state
    /// already holds the last line.
    func testTheFirstRowsDoNotWaitForTheLinesAfterThem() async {
        let offMain = XrayFollow.buildOffMain
        defer { XrayFollow.buildOffMain = offMain }
        XrayFollow.buildOffMain = { true }
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        var counts: [Int] = []
        let sink = f.$state.dropFirst().sink { counts.append($0?.chapters?.count ?? -1) }
        defer { sink.cancel() }
        f.take([Data(XrayFollowTests.snapshot().utf8)])
        for i in 0..<20 {
            f.take([Data(#"{"schema":1,"chapter":{"anchor":"n:\#(i)","offset":\#(1000 + i),"i":\#(10 + i),"title":"t\#(i)","kind":"prompt"}}"#.utf8)])
        }
        await f.settled()
        XCTAssertEqual(counts.first, 6, "the snapshot's six chapters first")
        XCTAssertEqual(counts.last, 26, "and the newest last")
        XCTAssertLessThanOrEqual(counts.count, 2, "the takes between them are not drawn")
    }

    /// The same through the reader's sink, as dch writes it: a big snapshot, then a line every 5 ms while it is built and
    /// after. The first rows land while the lines still come (the printed time is the wait). Green at base too: a build
    /// under the 100 ms between takes is never overtaken, so this pins the product's path and proves no fix.
    func testABusyStreamDoesNotHoldTheFirstRows() async {
        let offMain = XrayFollow.buildOffMain
        defer { XrayFollow.buildOffMain = offMain }
        XrayFollow.buildOffMain = { true }
        await XrayFollowTests().withFollow { fake, _ in
            let f = XrayFollow(target: XrayFollowTests.target("api"))
            let chapters = (0..<5000).map { #"{"anchor":"c:\#($0)","offset":\#($0),"i":\#($0 + 1),"title":"prompt \#($0) \#(String(repeating: "word ", count: 60))","kind":"prompt","response":"\#(String(repeating: "answer ", count: 60))"}"# }
            let t0 = Date()
            var landed: TimeInterval?
            let sink = f.$state.dropFirst().sink { _ in if landed == nil { landed = Date().timeIntervalSince(t0) } }
            defer { sink.cancel() }
            f.start("/fake/dch")
            fake.send(1, #"{"schema":1,"snapshot":{"schema":1,"chapters":["# + chapters.joined(separator: ",") + #"],"refs":[]}}"#)
            var i = 0
            while Date().timeIntervalSince(t0) < 4 {
                fake.send(1, #"{"schema":1,"chapter":{"anchor":"c:4999","offset":4999,"i":5000,"title":"edit \#(i)","kind":"prompt"}}"#)
                i += 1
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let streaming = Date().timeIntervalSince(t0), first = landed
            await f.settled()
            print("2870 first rows \(landed.map { String(format: "%.3f", $0) } ?? "none") s, stream \(String(format: "%.3f", streaming)) s, takes \(f.applies), swapped \(f.swapped)")
            XCTAssertNotNil(first, "rows while the stream goes on")
            f.stop()
        }
    }
}
