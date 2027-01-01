import Foundation
import os
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3634: the list of the network popup, from made-up connections and a made-up nettop. Nothing of this Mac is read or started.
final class NetProcessReaderTests: XCTestCase {
    /// What the made-up Mac says, and what was asked of it.
    private final class Mac: @unchecked Sendable {       // everything under the lock
        private let lock = NSLock()
        private var _flows: [RawFlow]? = [], _starts: [Int32: Int] = [:], _all: [NetProcInfo]? = [], _time = 100.0
        private var _reads = 0, _runs = 0, _leaves = 0, _second: (@Sendable () -> Void)?
        let gate = DispatchSemaphore(value: 0)
        private var _isHeld = false, _onRead: (@Sendable () -> Void)?
        var flows: [RawFlow]? { get { lock.withLock { _flows } } set { lock.withLock { _flows = newValue } } }
        var starts: [Int32: Int] { get { lock.withLock { _starts } } set { lock.withLock { _starts = newValue } } }
        var all: [NetProcInfo]? { get { lock.withLock { _all } } set { lock.withLock { _all = newValue } } }
        var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
        /// nettop does not answer before `gate` is signalled.
        var isHeld: Bool { get { lock.withLock { _isHeld } } set { lock.withLock { _isHeld = newValue } } }
        var onRead: (@Sendable () -> Void)? { get { lock.withLock { _onRead } } set { lock.withLock { _onRead = newValue } } }
        var second: (@Sendable () -> Void)? { lock.withLock { _second } }
        var reads: Int { lock.withLock { _reads } }
        var runs: Int { lock.withLock { _runs } }
        var leaves: Int { lock.withLock { _leaves } }

        func id(_ pid: Int32) -> ProcessIdentity? { starts[pid].map { ProcessIdentity(pid: pid, startSeconds: $0, startMicroseconds: 0) } }
        func reader() -> NetProcessReader {
            let flows = FlowSource(counted: { self.lock.withLock { self._reads += 1 }; self.onRead?(); return self.flows }, opened: { [RawFlow(pid: 1, socket: ProcessSocket(family: .ipv4, kind: .tcp), received: nil, sent: nil, key: "f")] },
                                   program: { pid in self.id(pid).map { FlowProgram(id: $0, name: "own\(pid)") } }, now: { self.time }, leave: { self.lock.withLock { self._leaves += 1 } })
            return NetProcessReader(NetProcessReader.Source(
                flows: FlowReader(flows),
                all: {
                    self.lock.withLock { self._runs += 1 }
                    if self.isHeld { self.gate.wait() }
                    return self.all
                },
                starts: StartReader(clock: { 100 }, start: { self.id($0) }, startTicks: { self.starts[$0] == nil ? nil : 1 }),
                now: { self.time },
                after: { _, queue, work in self.lock.withLock { self._second = { queue.async(execute: work) } } }))
        }
    }
    private func flow(_ pid: Int32, _ received: UInt64, _ far: String = "192.0.2.7", key: String = "a") -> RawFlow {
        RawFlow(pid: pid, socket: ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "192.0.2.1", port: 5), remote: .init(host: far, port: 443)), received: received, sent: 0, key: key, began: 5)
    }
    private func row(_ pid: Int32, _ down: Double, _ identity: ProcessIdentity? = nil) -> NetProcInfo {
        var row = NetProcInfo(pid: pid, name: "all\(pid)", downBytesPerSec: down, upBytesPerSec: 0)
        row.identity = identity
        return row
    }
    /// The reader works on queues of its own: waits for the word, and only a fault meets the end.
    private func wait(_ what: String, _ isThere: () -> Bool, line: UInt = #line) {
        let end = ContinuousClock.now + .seconds(20)
        while !isThere(), ContinuousClock.now < end { usleep(1_000) }
        XCTAssertTrue(isThere(), what, line: line)
    }
    private func shown(_ reader: NetProcessReader) -> [String] { reader.latest().rows.map { "\($0.name) \(Int($0.downBytesPerSec))" } }

    func testTheOwnOnesAreThereBeforeTheOthers() {
        let mac = Mac(), reader = mac.reader(), told = OSAllocatedUnfairLock(initialState: 0)
        reader.onUpdate = { told.withLock { $0 += 1 } }
        (mac.starts, mac.flows, mac.isHeld) = ([5: 10], [flow(5, 1_000)], true)
        mac.all = [row(5, 77, mac.id(5)), row(9, 300)]
        reader.refresh()
        wait("the second reading is asked for") { mac.second != nil }
        XCTAssertEqual(shown(reader), [], "one reading has no rate, and none is made up")
        XCTAssertEqual(reader.latest().others, .awaited)
        (mac.flows, mac.time) = ([flow(5, 1_500)], 100.25)
        mac.second?()
        wait("own rows") { told.withLock { $0 } == 1 }
        XCTAssertEqual(shown(reader), ["own5 2000"])
        XCTAssertEqual(reader.latest().rows.first?.identity, mac.id(5))
        XCTAssertEqual(reader.latest().others, .awaited, "nettop is not done")
        mac.isHeld = false
        mac.gate.signal()
        wait("the others") { told.withLock { $0 } == 2 }
        XCTAssertEqual(shown(reader), ["own5 2000", "all9 300"], "once each, the own number")
        mac.time = 103.25
        XCTAssertEqual(reader.latest().others, .read(secondsAgo: 3))
        // Idle now: what nettop said of it before does not come back.
        reader.refresh()
        wait("idle") { shown(reader) == ["all9 300"] }
    }

    /// The others are read again only after the pause; the own ones at each tick.
    func testNettopRests() {
        let mac = Mac(), reader = mac.reader()
        mac.all = [row(9, 300)]
        reader.refresh()
        wait("the first") { reader.latest().others == .read(secondsAgo: 0) && mac.reads == 1 }
        mac.time = 100 + NetProcessReader.pause - 0.5
        for reads in 2...4 {
            reader.refresh()
            reader.settle()
            XCTAssertEqual(mac.reads, reads)
        }
        XCTAssertEqual(mac.runs, 1)
        mac.time = 100 + NetProcessReader.pause
        reader.refresh()
        wait("due again") { mac.runs == 2 && reader.latest().others == .read(secondsAgo: 0) }
    }

    /// The pid of an own program that ended, used again by one of somebody else: it is another program.
    func testAPidUsedAgainIsAnotherProgram() {
        let mac = Mac(), reader = mac.reader()
        (mac.starts, mac.flows, mac.all) = ([5: 10], [flow(5, 1_000)], [])
        reader.refresh()
        reader.settle()
        (mac.flows, mac.time) = ([flow(5, 2_000)], 101)
        mac.second?()
        wait("own") { shown(reader) == ["own5 1000"] }
        let old = mac.id(5)
        // It has ended; nettop tells of the old one still, then of the new one.
        (mac.starts, mac.flows, mac.all, mac.time) = ([:], [], [row(5, 40, old)], 110)
        reader.refresh()
        wait("ended") { mac.runs == 2 && reader.latest().others == .read(secondsAgo: 0) && shown(reader) == [] }
        (mac.all, mac.time) = ([row(5, 60)], 120)
        reader.refresh()
        wait("the new one") { shown(reader) == ["all5 60"] }
        XCTAssertTrue(reader.latest().rows.first?.identity == nil)
        // And as an own one: what it has received before is no rate, and it has one row.
        (mac.starts, mac.flows, mac.time) = ([5: 90], [flow(5, 9_000)], 121)
        reader.settle()
        reader.refresh()
        reader.settle()
        XCTAssertEqual(shown(reader), ["all5 60"])
        (mac.flows, mac.time) = ([flow(5, 9_500)], 122)
        reader.refresh()
        reader.settle()
        XCTAssertEqual(shown(reader), ["own5 500"])
        XCTAssertEqual(reader.latest().rows.first?.identity, mac.id(5))
    }

    func testNettopFailsAndTheOwnRowsStay() {
        let mac = Mac(), reader = mac.reader()
        (mac.starts, mac.flows, mac.all) = ([5: 10], [flow(5, 1_000)], nil)
        reader.refresh()
        reader.settle()
        (mac.flows, mac.time) = ([flow(5, 2_000)], 101)
        mac.second?()
        wait("own") { shown(reader) == ["own5 1000"] }
        XCTAssertEqual(reader.latest().others, .awaited)
        // It is asked again at the next tick, and a later fault leaves what it said.
        mac.all = [row(9, 300)]
        reader.refresh()
        reader.settle()
        XCTAssertEqual(reader.latest().others, .read(secondsAgo: 0))
        (mac.all, mac.time) = (nil, 108)
        reader.refresh()
        reader.settle()
        XCTAssertEqual(mac.runs, 3)
        XCTAssertEqual(reader.latest().others, .read(secondsAgo: 7))
        XCTAssertTrue(shown(reader).contains("all9 300"))
    }

    /// macOS does not count the connections: all is as it was before, nettop at each tick for everybody.
    func testWithoutCountsNettopTellsOfAll() {
        let mac = Mac(), reader = mac.reader()
        (mac.starts, mac.flows) = ([1: 10, 5: 10], nil)
        mac.all = [row(5, 77, mac.id(5)), row(9, 300)]
        reader.refresh()
        wait("all rows") { shown(reader) == ["all9 300", "all5 77"] && reader.latest().others == .alike }
        wait("the flows are left") { mac.leaves == 1 }
        wait("each tick") { reader.refresh(); return mac.runs >= 3 }
        XCTAssertEqual(mac.reads, 1, "the open files are not gone through at each tick")
    }

    /// The popup closes before, during and after a reading: nothing stays open, and nothing lands.
    func testAfterTheCloseNothingRunsAndNothingLands() {
        let mac = Mac(), reader = mac.reader(), told = OSAllocatedUnfairLock(initialState: 0)
        reader.onUpdate = { told.withLock { $0 += 1 } }
        reader.leave()
        XCTAssertEqual(mac.leaves, 0, "nothing was open")
        (mac.starts, mac.flows, mac.all, mac.isHeld) = ([5: 10], [flow(5, 1_000)], [row(9, 300)], true)
        mac.onRead = { [weak reader] in                          // in the middle of the own reading
            let end = ContinuousClock.now + .seconds(20)
            while mac.runs == 0, ContinuousClock.now < end { usleep(1_000) }
            reader?.leave()
        }
        reader.refresh()
        wait("left once by the popup, once by the reading that ended later") { mac.leaves == 2 && mac.runs == 1 }
        XCTAssertTrue(mac.second == nil, "no second reading")
        mac.isHeld = false
        mac.gate.signal()
        reader.settle()
        XCTAssertEqual(reader.latest().others, .awaited)
        XCTAssertEqual(told.withLock { $0 }, 0, "the popup is closed")
        mac.onRead = nil
        reader.refresh()
        reader.settle()
        XCTAssertEqual(shown(reader), ["all9 300"])
        reader.leave()
        XCTAssertEqual(reader.latest().rows, [])
        XCTAssertEqual(reader.latest().others, .awaited)
        XCTAssertEqual(told.withLock { $0 }, 1, "only the rows of the second visit were told")
        let (reads, runs) = (mac.reads, mac.runs)
        mac.second?()
        reader.settle()
        XCTAssertEqual([mac.reads, mac.runs], [reads, runs], "a second reading that comes late finds nobody")
    }

    /// As `-t external` of nettop.
    func testWhatStaysInsideThisMacIsNotTraffic() {
        func flow(_ near: ProcessSocket.Address?, _ far: ProcessSocket.Address?) -> NetFlow {
            NetFlow(id: "a", program: FlowProgram(id: ProcessIdentity(pid: 5, startSeconds: 1, startMicroseconds: 0), name: "a"), socket: ProcessSocket(family: .ipv4, kind: .tcp, local: near, remote: far))
        }
        let mine = ProcessSocket.Address(host: "192.0.2.1", port: 5)
        for (near, far) in [(mine, .init(host: "127.0.0.1", port: 1)), (.init(host: "::1", port: 1), nil), (.init(host: "fe80::1", port: 1, zone: "lo0"), nil), (mine, .init(host: "192.0.2.1", port: 9))] as [(ProcessSocket.Address?, ProcessSocket.Address?)] {
            XCTAssertTrue(NetProcessReader.isInside(flow(near, far)), "\(String(describing: far))")
        }
        for (near, far) in [(mine, .init(host: "192.0.2.7", port: 1)), (mine, nil), (nil, nil), (.init(host: "fe80::2", port: 1, zone: "en0"), .init(host: "fe80::3", port: 1, zone: "en0"))] as [(ProcessSocket.Address?, ProcessSocket.Address?)] {
            XCTAssertFalse(NetProcessReader.isInside(flow(near, far)), "\(String(describing: far))")
        }
        let mac = Mac(), reader = mac.reader()
        (mac.starts, mac.flows) = ([5: 10, 6: 10], [self.flow(5, 1, "127.0.0.1"), self.flow(6, 1)])
        reader.refresh()
        wait("first") { mac.second != nil }
        (mac.flows, mac.time) = ([self.flow(5, 9_001, "127.0.0.1"), self.flow(6, 11)], 101)
        mac.second?()
        wait("only the one that talks to the outside") { shown(reader) == ["own6 10"] }
    }

    /// The first block of nettop has totals, not rates: alone it is no answer. (The header as macOS 27.3 writes it.)
    func testOnlyAWholeRunOfNettopIsAnAnswer() {
        let starts = StartReader(clock: { 0 }, start: { _ in nil }, startTicks: { _ in nil }), block = ",bytes_in,bytes_out,\nexample.41,300,0,\n"
        XCTAssertTrue(NetProcessReader.sample(starts: starts, read: { nil }) == nil)
        XCTAssertTrue(NetProcessReader.sample(starts: starts, read: { block }) == nil)
        XCTAssertEqual(NetProcessReader.sample(starts: starts, read: { block + block })?.map(\.pid), [41])
        XCTAssertEqual(NetProcessReader.sample(starts: starts, read: { block + ",bytes_in,bytes_out,\n" }), [], "nobody: that is an answer")
    }

    func testTheWordsUnderTheList() {
        XCTAssertTrue(StatsRowWords.others(.alike) == nil)
        XCTAssertEqual(StatsRowWords.others(.awaited), "macOS and other users: sampling…")
        XCTAssertEqual([0, 4.9, .infinity].map { StatsRowWords.others(.read(secondsAgo: $0)) }, [1, 4, 1].map { "macOS and other users: \($0) s ago" })
        XCTAssertEqual([NetOthers.alike, .awaited, .read(secondsAgo: 1)].map(StatsRowWords.noNetwork), ["Sampling…", "Sampling…", "No program uses the network now"])
    }

    /// Only the popup of the network reads; another popup, the closed one and a dark screen let the reader go.
    func testOnlyTheOpenNetworkPopupReads() {
        let mac = Mac(), queue = DispatchQueue(label: "test.stats.netproc"), snap = OSAllocatedUnfairLock(initialState: StatsSnapshot())
        mac.all = [row(9, 300)]
        var cfg = StatsPoller.Config()
        cfg.baseInterval = 3_600; cfg.activeInterval = 3_600     // each poll below is one that opening or waking makes
        // No echo is sent, and the address that others see is not asked for.
        URLProtocol.registerClass(NoRequests.self)
        defer { URLProtocol.unregisterClass(NoRequests.self) }
        let pinger = NetPingReader.pinger
        NetPingReader.pinger = { _, _, _ in 5 }
        defer { NetPingReader.pinger = pinger }
        let reader = mac.reader()
        let net = StatsPoller(modules: [.network], config: cfg, deliverQueue: queue, gpuProc: { GPUProcessReader() }, netProc: { reader })
        net.onSnapshot = { one in snap.withLock { $0 = one } }
        defer { net.stop() }
        func settle() { for _ in 0..<3 { _ = net.history("net.up"); queue.sync {} } }
        net.start()
        settle()
        net.setPopupActive(true, module: .cpu)
        settle()
        XCTAssertEqual([mac.reads, mac.runs], [0, 0], "another popup")
        net.setPopupActive(true, module: .network)
        wait("the rows") { settle(); return snap.withLock { $0.topByNetwork?.map(\.pid) } == [9] }
        XCTAssertTrue(snap.withLock { $0.networkOthers } != .awaited)
        reader.settle()
        XCTAssertEqual(mac.reads, 1)
        net.setPaused(true)
        settle()
        wait("dark screen") { mac.leaves == 1 }
        net.setPaused(false)
        wait("awake") { settle(); return mac.runs == 2 && mac.reads == 2 }
        reader.settle()
        net.setPopupActive(false)
        settle()
        wait("closed") { mac.leaves == 2 }
        net.setPopupActive(true, module: .cpu)
        settle()
        XCTAssertTrue(snap.withLock { $0.topByNetwork } == nil, "the list of an earlier popup is not shown again")
        XCTAssertEqual([mac.reads, mac.runs], [2, 2])
    }
}

/// Every request fails at once, and none leaves this Mac.
private final class NoRequests: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
