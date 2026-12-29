import Network
import XCTest
@testable import StatsCore

// #3179: ping, traceroute and whois without windows. No row touches a network or looks a name up: clock, socket, resolver and
// connection are fakes. The real sockets go to 127.0.0.1 (pings, one whois server of the row's own).

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ t: T) { lock.withLock { items.append(t) } }
    var all: [T] { lock.withLock { items } }
}

/// Stands still until told. Hands results over after each block, or keeps them while `holds`.
private final class FakeClock: @unchecked Sendable {
    private var time = 100.0, next = 0
    private var timers: [(id: Int, at: Double, block: @Sendable () -> Void)] = []
    private var held: [@Sendable () -> Void] = []
    var holds = false
    /// Like a timer that has fired and waits for the lock: taking it back does nothing.
    var cancelsTooLate = false

    var waiting: Int { timers.count }
    var now: Double { time }

    var clock: NetClock {
        NetClock(now: { self.time }, after: { seconds, block in
            self.next += 1
            let id = self.next
            self.timers.append((id, self.time + max(0, seconds), block))
            return { if !self.cancelsTooLate { self.timers.removeAll { $0.id == id } } }
        })
    }
    var deliver: NetDeliver { { self.held.append($0) } }

    func flush() {
        while !holds, !held.isEmpty { held.removeFirst()() }
    }

    func advance(_ seconds: Double = 0) {
        let end = time + seconds
        flush()
        while let t = timers.min(by: { ($0.at, $0.id) < ($1.at, $1.id) }), t.at <= end + 1e-9 {
            timers.removeAll { $0.id == t.id }
            time = max(time, t.at)
            t.block()
            flush()
        }
        time = max(time, end)
    }
}

/// Like macOS: a packet leaves with the hop limit its socket has when the burst is over, not with the one it had at the send. A burst
/// is what is sent while the clock stands still.
private final class FakeSocket: NetEchoSocket, @unchecked Sendable {
    struct Sent { var hop: Int; let packet: [UInt8], to: NetAddress, at: Double, order: Int }
    /// nil: it only sends.
    let received: (@Sendable (NetDatagram) -> Void)?
    var hop = 64, takesHops = true, code: Int32 = 0
    var sent: [Sent] = [], limits: [Int] = [], closes = 0
    private unowned let net: FakeNet

    init(_ net: FakeNet, _ received: (@Sendable (NetDatagram) -> Void)?) { self.net = net; self.received = received }
    func setHopLimit(_ hops: Int) -> Bool {
        limits.append(hops)
        guard takesHops else { return false }
        hop = hops
        for i in sent.indices where sent[i].at == net.now() { sent[i].hop = hops }
        return true
    }
    func send(_ packet: [UInt8], to: NetAddress) -> Int32 {
        net.order += 1
        sent.append(Sent(hop: hop, packet: packet, to: to, at: net.now(), order: net.order))
        return code
    }
    func close() { closes += 1 }
}

private final class FakeNet: @unchecked Sendable {
    var sockets: [FakeSocket] = [], refuses: Int32?, prepare: (FakeSocket) -> Void = { _ in }
    /// The hop whose socket cannot be opened.
    var refusesHop: Int?
    var now: () -> Double = { 0 }, order = 0
    var open: NetEchoOpener {
        { _, received in
            if let code = self.refuses { return .failure(NetSocketError(code: code)) }
            if received == nil, self.run.count == self.refusesHop { return .failure(NetSocketError(code: EMFILE)) }
            let s = FakeSocket(self, received)
            self.prepare(s)
            self.sockets.append(s)
            return .success(s)
        }
    }
    var closes: [Int] { sockets.map(\.closes) }

    // A trace opens the socket that hears first, then one for each hop.
    var runs: Int { sockets.filter { $0.received != nil }.count }
    var run: [FakeSocket] { Array(sockets[(sockets.lastIndex { $0.received != nil } ?? 0)...]) }
    /// Of the newest trace, in the order sent.
    var sent: [FakeSocket.Sent] { run.flatMap(\.sent).sorted { $0.order < $1.order } }
    func hear(_ d: NetDatagram) { run.first?.received?(d) }
    var areClosedOnce: Bool { !sockets.isEmpty && closes.allSatisfy { $0 == 1 } }
}

private func ip(_ text: String) -> NetAddress { NetAddress(text)! }

/// #3181: the rows of the Traceroute window use it too.
enum Packet {
    static func header(_ proto: UInt8, to: [UInt8]) -> [UInt8] {
        [0x45, 0, 0, 0, 0, 0, 0, 0, 1, proto, 0, 0, 192, 0, 2, 99] + to
    }
    /// What the target sends back for a request.
    static func reply(_ request: [UInt8], from: NetAddress, content: [UInt8]? = nil) -> NetDatagram {
        var icmp: [UInt8] = Array(request[0..<8])
        icmp[0] = from.isV6 ? 129 : 0
        icmp += content ?? Array(request[8...])
        return NetDatagram(from: from, bytes: (from.isV6 ? [] : header(1, to: [192, 0, 2, 99])) + icmp)
    }
    /// What a router sends about a request.
    static func error(_ type: UInt8, _ code: UInt8, _ request: [UInt8], to: NetAddress, from: NetAddress) -> NetDatagram {
        let six: [UInt8] = [0x60, 0, 0, 0, 0, 40, 58, 1] + [UInt8](repeating: 0, count: 16)
        var bytes: [UInt8] = to.isV6 ? [] : header(1, to: [192, 0, 2, 99])
        bytes += [type, code, 0, 0, 0, 0, 0, 0]
        bytes += to.isV6 ? six + to.bytes : header(1, to: to.bytes)
        bytes += request[0..<8]
        return NetDatagram(from: from, bytes: bytes)
    }
}

// MARK: - The target

final class NetTargetTests: XCTestCase {
    private func name(_ s: String) -> Result<NetTarget, NetTargetError> { .success(.name(s)) }
    private func address(_ s: String) -> Result<NetTarget, NetTargetError> { .success(.address(ip(s))) }

    func testEveryFormOfAnAddress() {
        for s in ["192.0.2.7", " 192.0.2.7\n", "192.0.2.7.", "[192.0.2.7]", "192.0.2.7:443", "http://192.0.2.7/a", "user:pw@192.0.2.7"] {
            XCTAssertEqual(NetTarget.parse(s), address("192.0.2.7"), s)
        }
        for s in ["2001:db8::7", "2001:DB8:0::7", "[2001:db8::7]", "[2001:db8::7]:80", "https://[2001:db8::7]:8443/x?y#z", "2001:db8::7/x"] {
            XCTAssertEqual(NetTarget.parse(s), address("2001:db8::7"), s)
        }
        let lo = if_nametoindex("lo0")
        for s in ["fe80::1%lo0", "[fe80::1%lo0]", "fe80::1%\(lo)", "http://[fe80::1%25lo0]/"] {
            XCTAssertEqual(NetTarget.parse(s), .success(.address(NetAddress(bytes: ip("fe80::1").bytes, scope: lo)!)), s)
        }
        XCTAssertEqual(ip("fe80::1%lo0").text, "fe80::1%lo0")
    }

    func testEveryFormOfAName() {
        for s in ["example.com", "  Example.COM. ", "example.com:8080", "https://example.com", "https://me:p@ss@example.com:1/a@b?c#d",
                  "ftp://example.com/x y", "me@example.com", "example.com/path:1", "https://example.com:"] {
            XCTAssertEqual(NetTarget.parse(s), name("example.com"), s)
        }
        XCTAssertEqual(NetTarget.parse("localhost"), name("localhost"))
        XCTAssertEqual(NetTarget.parse("_dns.a-b.example"), name("_dns.a-b.example"))
        XCTAssertEqual(NetTarget.parse("https://bücher.example/"), name("xn--bcher-kva.example"))
    }

    func testEveryWrongOneSaysWhichKindOfWrong() {
        for s in ["", "  ", "\n\t"] { XCTAssertEqual(NetTarget.parse(s), .failure(.empty)) }
        let long = String(repeating: "a", count: 64)
        for s in ["two words", "exa\nmple.com", "example.com\r\nx", "a\0b", "a..b", ".", "-a.com", "a-.com", "\(long).com", "300.1.1.1", "10.1", "12345",
                  "0x7f.1", "0x7f000001", "example.com:99999", "example.com:x", "[2001:db8::7", "[example.com]", "[::1]x", "1:2:3",
                  "192.0.2.7%lo0", "fe80::1%nosuch0", "http://", "://a", "1x://a", "a!b.com",
                  Array(repeating: "abcdefgh", count: 30).joined(separator: ".")] {
            XCTAssertEqual(NetTarget.parse(s), .failure(.notAnAddressOrName), s)
        }
        let all: [NetTargetError] = [.empty, .notAnAddressOrName, .noSuchName, .noNetwork, .tookTooLong, .lookupFailed]
        XCTAssertEqual(Set(all.map(\.sentence)).count, all.count)
    }

    func testWhichAddressesArePublic() {
        for s in ["0.0.0.0", "10.1.2.3", "100.64.0.1", "127.0.0.1", "169.254.1.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "224.0.0.1",
                  "255.255.255.255", "::", "::1", "fe80::1", "fc00::1", "fd12::1", "ff02::1", "::ffff:10.0.0.1", "::127.0.0.1",
                  "64:ff9b::c0a8:101", "2002:7f00:1::1", "::ffff:169.254.169.254"] {
            XCTAssertFalse(ip(s).isPublic, s)
        }
        for s in ["1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1", "::ffff:1.1.1.1", "64:ff9b::101:101", "2002:101:101::1"] {
            XCTAssertTrue(ip(s).isPublic, s)
        }
    }

    func testALookupGivesEveryAddressAndSaysWhichIsUsed() {
        let c = FakeClock(), asked = Box<String>(), got = Box<Result<NetFound, NetTargetError>>()
        let l = NetLookup(clock: c.clock, resolve: { n, done in asked.add(n); done(.success([ip("192.0.2.1"), ip("2001:db8::1")])) }, deliver: c.deliver)
        l.start(.name("example.com")) { got.add($0) }
        XCTAssertEqual(asked.all, [], "not on the caller's thread")
        c.advance()
        XCTAssertEqual(got.all, [.success(NetFound(name: "example.com", addresses: [ip("192.0.2.1"), ip("2001:db8::1")], used: ip("192.0.2.1")))])
        XCTAssertEqual(try? got.all.last?.get().sentence, "example.com has 2 addresses. Using the first one, 192.0.2.1.")
        XCTAssertEqual(c.waiting, 0)
        l.start(.address(ip("192.0.2.5"))) { got.add($0) }
        c.advance()
        XCTAssertEqual(try? got.all.last?.get().used, ip("192.0.2.5"))
        l.start(.name("a\nb")) { got.add($0) }
        c.advance()
        XCTAssertEqual(got.all.last, .failure(.notAnAddressOrName))
        XCTAssertEqual(asked.all, ["example.com"], "an address and a bad name are never looked up")
    }

    func testALookupThatFailsIsSlowOrIsGivenUp() {
        let c = FakeClock(), answers = Box<@Sendable (NetResolved) -> Void>(), got = Box<Result<NetFound, NetTargetError>>()
        var l: NetLookup? = NetLookup(clock: c.clock, resolve: { _, done in answers.add(done) }, deliver: c.deliver)
        l?.start(.name("a.example"), timeout: 5) { got.add($0) }
        c.advance(5)
        XCTAssertEqual(got.all, [.failure(.tookTooLong)])
        answers.all.last?(.success([ip("192.0.2.1")]))
        c.advance()
        XCTAssertEqual(got.all.count, 1, "too late")
        l?.start(.name("a.example")) { got.add($0) }
        c.advance()
        answers.all.last?(.success([]))
        c.advance()
        XCTAssertEqual(got.all.last, .failure(.noSuchName))
        l?.start(.name("a.example")) { got.add($0) }
        l?.stop()
        c.advance()
        XCTAssertEqual(answers.all.count, 2, "stopped before it began")
        l?.start(.name("a.example")) { got.add($0) }
        c.advance()
        weak var gone = l
        l = nil
        XCTAssertTrue(gone == nil)
        answers.all.last?(.success([ip("192.0.2.1")]))
        c.advance(60)
        XCTAssertEqual(got.all.count, 2)
        XCTAssertEqual(c.waiting, 0)
        XCTAssertEqual([NetLookup.failure(EAI_NONAME, hasNetwork: true), NetLookup.failure(EAI_NONAME, hasNetwork: false),
                        NetLookup.failure(EAI_AGAIN, hasNetwork: true), NetLookup.failure(EAI_FAIL, hasNetwork: true)],
                       [.noSuchName, .noNetwork, .tookTooLong, .lookupFailed])
    }
}

// MARK: - Ping

final class NetPingTests: XCTestCase {
    private let c = FakeClock(), net = FakeNet(), got = Box<NetPing.Event>()
    private let target = ip("192.0.2.1"), router = ip("192.0.2.254")

    private func make(firstSeq: UInt16 = 0) -> NetPing { NetPing(clock: c.clock, open: net.open, id: 0x1234, firstSeq: firstSeq, deliver: c.deliver) }
    private func started(_ a: NetAddress? = nil, firstSeq: UInt16 = 0) -> NetPing {
        let p = make(firstSeq: firstSeq), got = self.got
        p.start(a ?? target) { got.add($0) }
        c.advance()
        return p
    }
    private var pings: [NetPingUpdate] { got.all.compactMap { if case let .ping(u) = $0 { u } else { nil } } }
    private var last: [UInt8] { net.sockets.last?.sent.last?.packet ?? [UInt8](repeating: 0, count: 40) }
    private func receive(_ d: NetDatagram) { net.sockets.last?.received?(d); c.flush() }
    private func isMs(_ o: NetPingOutcome?, _ ms: Double, line: UInt = #line) {
        guard case let .answered(x)? = o else { return XCTFail("\(String(describing: o))", line: line) }
        XCTAssertEqual(x, ms, accuracy: 0.001, line: line)
    }

    func testAnAnswerHasItsTimeAndTheNextPingLeavesAfterASecond() {
        for a in [target, ip("2001:db8::1")] {
            let p = started(a), n = pings.count
            XCTAssertEqual(last.count, 40)
            XCTAssertEqual(last.first, a.isV6 ? 128 : 8)
            if !a.isV6 { XCTAssertEqual(NetPingReader.checksum(last), 0) }
            c.advance(0.012)
            receive(Packet.reply(last, from: a))
            XCTAssertEqual(pings.count, n + 1)
            isMs(pings.last?.outcome, 12)
            XCTAssertEqual(net.sockets.last?.sent.count, 1)
            c.advance(0.988)
            XCTAssertEqual(net.sockets.last?.sent.count, 2)
            XCTAssertEqual(net.sockets.last?.sent.last?.to, a)
            p.stop()
        }
    }

    func testALateAnswerIsLostAndNeverTheNextOnes() {
        let p = started()
        let first = last
        c.advance(1)
        XCTAssertEqual(pings.map(\.outcome), [.lost])
        c.advance(0.01)
        receive(Packet.reply(first, from: target))
        XCTAssertEqual(pings.count, 1, "the answer to the first ping says nothing about the second")
        receive(Packet.reply(last, from: target))
        isMs(pings.last?.outcome, 10)
        XCTAssertEqual(pings.last?.whole.lost, 1)
        receive(Packet.reply(last, from: target))
        XCTAssertEqual(pings.count, 2, "a second answer to one ping")
        p.stop()
    }

    func testUnreachableSaysWhoSaidSo() {
        let p = started()
        receive(Packet.error(3, 1, last, to: ip("192.0.2.77"), from: router))
        XCTAssertEqual(pings.count, 0, "about a ping to somebody else")
        receive(Packet.error(3, 1, last, to: target, from: router))
        XCTAssertEqual(pings.map(\.outcome), [.unreachable(by: router, .host)])
        net.sockets.last?.code = EHOSTUNREACH
        c.advance(1)
        XCTAssertEqual(pings.last?.outcome, .unreachable(by: nil, .system(EHOSTUNREACH)))
        XCTAssertEqual(pings.last?.whole.lost, 2)
        p.stop()
        let six = ip("2001:db8::1"), q = started(six)
        receive(Packet.error(1, 0, last, to: six, from: ip("2001:db8::fe")))
        XCTAssertEqual(pings.last?.outcome, .unreachable(by: ip("2001:db8::fe"), .network))
        q.stop()
    }

    func testOtherAddressWrongContentAndAnswersThatAreNotOurs() {
        let p = started()
        var foreign = last
        foreign[4] ^= 1   // another program's id
        receive(Packet.reply(foreign, from: target))
        receive(NetDatagram(from: target, bytes: []))
        receive(NetDatagram(from: target, bytes: [0x4f, 0, 0]))
        receive(NetDatagram(from: target, bytes: last))   // a request, not an answer
        XCTAssertEqual(pings.count, 0)
        receive(Packet.reply(last, from: router))
        XCTAssertEqual(pings.map(\.outcome), [.otherAddress(router, ms: 0)])
        c.advance(1)
        receive(Packet.reply(last, from: target, content: [1, 2, 3]))
        XCTAssertEqual(pings.last?.outcome, .wrongContent(ms: 0))
        XCTAssertEqual(pings.last?.whole.fromOtherAddress, 1)
        XCTAssertEqual(pings.last?.whole.withWrongContent, 1)
        XCTAssertEqual(pings.last?.whole.lost, 0)
        XCTAssertTrue(pings.last?.whole.average == nil)
        p.stop()
    }

    func testTheNumbersWrapRound() {
        let p = started(firstSeq: .max)
        XCTAssertEqual(Array(last[6..<8]), [0xff, 0xff])
        receive(Packet.reply(last, from: target))
        c.advance(1)
        XCTAssertEqual(Array(last[6..<8]), [0, 0])
        receive(Packet.reply(last, from: target))
        XCTAssertEqual(pings.map(\.number), [1, 2])
        isMs(pings.last?.outcome, 0)
        p.stop()
    }

    func testStatisticsWithLossesByHand() throws {
        let s = NetPingStatistics([.lost, .answered(ms: 10), .lost, .answered(ms: 20), .unreachable(by: nil, .host), .answered(ms: 30), .lost, .answered(ms: 40)])
        XCTAssertEqual([s.sent, s.lost], [8, 4])
        XCTAssertEqual(s.lostShare, 0.5)
        XCTAssertEqual(try XCTUnwrap(s.average), 25, accuracy: 1e-9)
        XCTAssertEqual([s.minimum, s.maximum], [10, 40])
        XCTAssertEqual(try XCTUnwrap(s.deviation), 125.0.squareRoot(), accuracy: 1e-9)
        let none = NetPingStatistics([.lost])
        XCTAssertTrue(none.average == nil && none.minimum == nil && none.maximum == nil && none.deviation == nil)
        XCTAssertEqual(NetPingStatistics().lostShare, 0)
    }

    func testTheKeptHistoryEndsAndTheWholeRunDoesNot() {
        let p = started()
        c.advance(0.5)
        receive(Packet.reply(last, from: target))   // 500 ms, the only answer
        c.advance(Double(NetPing.keeps) - 0.5)
        XCTAssertEqual(pings.last?.kept.sent, 600)
        XCTAssertEqual(pings.last?.kept.maximum ?? 0, 500, accuracy: 0.001)
        c.advance(1)
        XCTAssertEqual(pings.last?.kept.sent, 600)
        XCTAssertEqual(pings.last?.kept.lost, 600)
        XCTAssertTrue(pings.last?.kept.average == nil)
        XCTAssertEqual(pings.last?.whole.sent, 601)
        XCTAssertEqual(pings.last?.whole.maximum ?? 0, 500, accuracy: 0.001)
        p.stop()
    }

    func testStopFromEveryStateClosesOnceAndNothingComesAfter() {
        let p = make(), got = self.got
        p.start(target) { got.add($0) }
        p.stop()
        c.advance(5)
        XCTAssertEqual(net.sockets.count, 0, "stopped while starting")
        let q = started()
        c.holds = true
        receive(Packet.reply(last, from: target))   // on its way to the owner
        q.stop()
        let second = Box<NetPing.Event>()
        c.holds = false
        c.flush()
        XCTAssertEqual(got.all, [])
        receive(Packet.reply(last, from: target))
        q.stop()
        XCTAssertEqual(net.closes, [1])
        XCTAssertEqual(c.waiting, 0)
        q.start(target) { got.add($0) }
        c.advance()
        c.holds = true
        receive(Packet.reply(last, from: target))
        q.start(target) { second.add($0) }
        c.holds = false
        c.advance()
        XCTAssertEqual(second.all, [], "a result of the run before")
        XCTAssertEqual(got.all, [])
        XCTAssertEqual(net.closes, [1, 1, 0])
        q.stop()
        XCTAssertEqual(net.closes, [1, 1, 1])
    }

    /// #3182: the latency in the menu bar.
    func testTheMenuBarCountsOnlyTheAnswerToItsOwnPing() {
        let own = Packet.reply(NetEcho.request(0x1234, 0x0506, isV6: false), from: target).bytes
        func isReply(_ b: [UInt8], count: Int? = nil, id: UInt16 = 0x1234, seq: UInt16 = 0x0506) -> Bool {
            NetPingReader.isReply(b, count: count ?? b.count, id: id, seq: seq)
        }
        XCTAssertTrue(isReply(own))
        XCTAssertTrue(isReply(Array(own.dropFirst(20))), "without the IPv4 header")
        XCTAssertFalse(isReply(own, id: 0x1235), "another program's ping with the same number")
        XCTAssertFalse(isReply(own, seq: 0x0507))
        XCTAssertFalse(isReply(own, count: 27), "cut")
        XCTAssertFalse(isReply(NetEcho.request(0x1234, 0x0506, isV6: false)), "a request")
        XCTAssertFalse(isReply([], count: 0))
    }

    func testAnAnswerToTheRunBeforeIsNotOneOfThisRun() {
        let p = started()
        let first = last
        c.advance(0.18)
        p.start(target) { [got] in got.add($0) }
        c.advance()
        c.advance(0.02)
        receive(Packet.reply(first, from: target))
        XCTAssertEqual(pings, [], "it took 200 ms, not 20")
        receive(Packet.reply(last, from: target))
        isMs(pings.last?.outcome, 20)
        XCTAssertEqual(pings.last?.number, 1)
        p.stop()
    }

    func testAFailedStartAndADroppedOwnerLeaveNothingOpen() {
        net.refuses = EPERM
        let p = started()
        XCTAssertEqual(got.all, [.failed(.noSocket(EPERM))])
        XCTAssertEqual(c.waiting, 0)
        net.refuses = nil
        var q: NetPing? = started()
        XCTAssertEqual(net.sockets.count, 1)
        weak var gone = q
        q = nil
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(net.closes, [1])
        XCTAssertEqual(c.waiting, 0)
        receive(Packet.reply(last, from: target))
        XCTAssertEqual(got.all.count, 1)
        p.stop()
    }

    /// The one real ICMP socket: this Mac itself.
    func testARealPingToThisMac() throws {
        let done = expectation(description: "one ping"), got = Box<NetPing.Event>()
        done.assertForOverFulfill = false
        let p = NetPing()
        p.start(ip("127.0.0.1")) { got.add($0); done.fulfill() }
        wait(for: [done], timeout: 20)
        p.stop()
        guard case let .ping(u)? = got.all.first else { throw XCTSkip("no ICMP socket here") }
        guard case .answered = u.outcome else { throw XCTSkip("this Mac does not answer itself: \(u.outcome)") }
        XCTAssertEqual(u.whole.sent, 1)
    }
}

// MARK: - Traceroute

final class NetTraceTests: XCTestCase {
    private enum Answer { case router(String), target, unreachable(String), late(String) }
    private let c = FakeClock(), net = FakeNet(), got = Box<NetTraceUpdate>(), named = Box<NetAddress>(), names = Box<@Sendable (String?) -> Void>()
    private var target = ip("192.0.2.1")
    private var answered: [Int] = [], most = 0

    private func make() -> NetTrace {
        net.now = { [c] in c.now }
        return NetTrace(clock: c.clock, open: net.open, reverse: { [named, names] in named.add($0); names.add($2) }, id: 0x4321, deliver: c.deliver)
    }
    private func start(_ t: NetTrace) { let got = self.got; t.start(target) { got.add($0) } }
    private var state: NetTraceState? { got.all.last?.state }
    private var hops: [NetTraceHop] { got.all.last?.hops ?? [] }

    /// Answers what was sent, 10 ms later, and what is sent then, until nothing new leaves.
    private func play(_ route: (_ hop: Int, _ nth: Int) -> Answer?) {
        c.advance()
        guard net.runs > 0 else { return }
        while answered.count < net.runs { answered.append(0) }
        let k = net.runs - 1
        while answered[k] < net.sent.count {
            let all = net.sent, before = answered[k], new = Array(all[before...])
            most = max(most, new.count)
            answered[k] = all.count
            c.advance(0.01)
            for (i, p) in new.enumerated() {
                let nth = all[..<(before + i)].filter { $0.hop == p.hop }.count
                switch route(p.hop, nth) {
                case let .router(a)?: net.hear(Packet.error(target.isV6 ? 3 : 11, 0, p.packet, to: target, from: ip(a)))
                case let .unreachable(a)?: net.hear(Packet.error(3, 13, p.packet, to: target, from: ip(a)))
                case .target?: net.hear(Packet.reply(p.packet, from: target))
                case .late?, nil: break
                }
            }
            c.flush()
        }
    }
    private func ms(_ hop: NetTraceHop?) -> [Int] {
        (hop?.times ?? []).map { if case let .answered(x) = $0 { Int(x.rounded()) } else { -1 } }
    }

    func testAShortRouteEndsAtTheTarget() {
        for a in ["192.0.2.1", "2001:db8::1"] {
            target = ip(a)
            let r = target.isV6 ? "2001:db8::" : "198.51.100."
            let t = make()
            start(t)
            play { hop, _ in hop < 3 ? .router(r + "\(hop)") : .target }
            XCTAssertEqual(state, .complete)
            XCTAssertEqual(hops.map(\.number), [1, 2, 3])
            XCTAssertEqual(hops.map(\.isTarget), [false, false, true])
            XCTAssertEqual(hops.map(\.addresses), [[ip(r + "1")], [ip(r + "2")], [target]])
            XCTAssertEqual(ms(hops.first), [10, 10, 10, 10])
            XCTAssertTrue(net.areClosedOnce)
            XCTAssertEqual(c.waiting, 0)
        }
        XCTAssertEqual(named.all, [], "no name was asked for")
    }

    func testASilentHopAndTwoRoutersAtOneHop() {
        let t = make()
        start(t)
        play { hop, nth in
            switch hop {
            case 1: .router(nth % 2 == 0 ? "198.51.100.1" : "198.51.100.9")
            case 2: nil
            case 3: nth == 1 ? nil : .router("198.51.100.3")
            default: .target
            }
        }
        XCTAssertEqual(state, .tracing, "it still waits for the silent hop")
        c.advance(1)
        XCTAssertEqual(state, .complete)
        XCTAssertEqual(hops.count, 4)
        XCTAssertEqual(hops.first?.addresses, [ip("198.51.100.1"), ip("198.51.100.9")])
        XCTAssertEqual(hops.dropFirst().first?.times, [.none, .none, .none, .none])
        XCTAssertEqual(ms(hops.dropFirst(2).first), [10, -1, 10, 10])
    }

    func testATargetThatNeverAnswersStopsAtTheLimitInAFewSecondsWithSixteenAtMost() {
        let t = make(), began = c.now
        start(t)
        for _ in 0..<8 where state != .stoppedAtLimit {
            play { hop, _ in hop == 1 ? .router("198.51.100.1") : nil }
            XCTAssertLessThanOrEqual(most, 16)
            c.advance(1)
        }
        XCTAssertEqual(state, .stoppedAtLimit)
        XCTAssertEqual(hops.count, 20)
        XCTAssertEqual(net.sent.count, 80)
        XCTAssertEqual(net.run.count, 21, "one that hears, one for each hop")
        XCTAssertLessThanOrEqual(c.now - began, 8.1)
        XCTAssertEqual(most, 16)
        XCTAssertTrue(net.areClosedOnce)
        XCTAssertEqual(c.waiting, 0)
    }

    func testNoRouterAtAllIsNotATableOfStars() {
        let t = make()
        start(t)
        c.advance(6)
        XCTAssertEqual(state, .failed(.noRouterHeard), "a silent route")
        XCTAssertTrue(net.areClosedOnce)
        start(t)
        play { hop, _ in hop < 4 ? nil : .target }
        c.advance(1)
        XCTAssertEqual(state, .failed(.noRouterHeard), "the target answers, no router does")
        net.prepare = { $0.takesHops = false }
        start(t)
        c.advance()
        XCTAssertEqual(state, .failed(.noHopLimit))
        XCTAssertEqual(net.sent.count, 0)
        XCTAssertEqual(net.run.count, 2)
        net.prepare = { $0.code = ENETUNREACH }
        start(t)
        c.advance()
        XCTAssertEqual(state, .failed(.unreachable(by: nil, .system(ENETUNREACH))))
        net.prepare = { _ in }
        start(t)
        play { _, _ in .target }
        XCTAssertEqual(state, .complete, "a neighbour has no router before it")
        XCTAssertEqual(hops.count, 1)
        XCTAssertEqual(net.runs, 5)
        XCTAssertTrue(net.areClosedOnce)
        XCTAssertEqual(c.waiting, 0)
    }

    func testUnreachableEndsTheRouteAndSaysWhoSaidSo() {
        let t = make()
        start(t)
        play { hop, _ in hop == 1 ? .router("198.51.100.1") : hop == 2 ? .unreachable("198.51.100.2") : nil }
        c.advance(1)
        XCTAssertEqual(state, .failed(.unreachable(by: ip("198.51.100.2"), .forbidden)))
        XCTAssertEqual(hops.map(\.number), [1, 2])
        XCTAssertEqual(hops.last?.times, [NetTraceTime](repeating: .unreachable(.forbidden), count: 4))
        XCTAssertEqual(net.sent.count, 20, "nothing beyond what was under way")
    }

    func testLateAndForeignAnswersCountForNothing() {
        let t = make()
        start(t)
        c.advance()
        guard let first = net.sent.first else { return XCTFail("nothing sent") }
        var foreign = first.packet
        foreign[4] ^= 1
        net.hear(Packet.error(11, 0, foreign, to: target, from: ip("198.51.100.1")))
        net.hear(Packet.error(11, 0, first.packet, to: ip("192.0.2.77"), from: ip("198.51.100.1")))
        net.hear(Packet.reply(first.packet, from: target, content: [1]))
        c.advance(1.2)
        net.hear(Packet.error(11, 0, first.packet, to: target, from: ip("198.51.100.1")))
        c.flush()
        XCTAssertEqual(hops.first?.addresses, [])
        XCTAssertEqual(hops.first?.times, [.none, .none, .none, .none])
        t.stop()
    }

    func testContinuousTwiceIsOneTableAndTheNewestTakesTheOldestsPlace() {
        let t = make()
        let route: (Int, Int) -> Answer? = { hop, _ in hop < 3 ? .router("198.51.100.\(hop)") : .target }
        start(t)
        play(route)
        XCTAssertEqual(state, .complete)
        for turn in 1...2 {
            t.setContinuous(true)
            t.setContinuous(true)
            c.advance()
            XCTAssertEqual(state, .continuous)
            XCTAssertEqual(net.runs, 1 + turn)
            XCTAssertEqual(net.sent.map(\.hop), [1, 2, 3], "one ping a hop and round")
            c.advance(0.04)
            for p in net.sent { net.hear(p.hop < 3 ? Packet.error(11, 0, p.packet, to: target, from: ip("198.51.100.\(p.hop)")) : Packet.reply(p.packet, from: target)) }
            c.flush()
            XCTAssertEqual(ms(hops.first), turn == 1 ? [40, 10, 10, 10] : [40, 40, 10, 10])
            c.advance(0.9)
            XCTAssertEqual(net.sent.count, 3, "a second between rounds")
            t.setContinuous(false)
            c.advance(5)
            XCTAssertEqual(state, .complete)
            XCTAssertEqual(net.sent.count, 3)
            XCTAssertEqual(hops.map(\.number), [1, 2, 3])
            XCTAssertEqual(c.waiting, 0)
        }
        XCTAssertEqual(net.runs, 3)
        XCTAssertTrue(net.areClosedOnce)
        t.setContinuous(true)   // before the start: the rounds follow the first round on the same sockets
        start(t)
        play(route)
        XCTAssertEqual(state, .continuous)
        c.advance(1)
        XCTAssertEqual(net.sent.suffix(4).map(\.hop), [6, 1, 2, 3])
        t.stop()
        XCTAssertTrue(net.areClosedOnce)
    }

    func testEachHopLeavesThroughItsOwnSocketWhoseLimitIsSetOnce() {
        let route: (Int, Int) -> Answer? = { hop, _ in hop < 3 ? .router("198.51.100.\(hop)") : .target }
        let t = make()
        t.setContinuous(true)
        start(t)
        play(route)
        XCTAssertEqual(hops.map(\.addresses), [[ip("198.51.100.1")], [ip("198.51.100.2")], [target]], "sixteen left at once")
        for _ in 0..<2 { c.advance(1); play(route) }
        XCTAssertEqual(state, .continuous)
        XCTAssertEqual(net.run.first?.sent.count, 0, "the one that hears")
        XCTAssertEqual(net.run.first?.limits, [])
        let senders = net.run.dropFirst()
        XCTAssertEqual(senders.map(\.limits), [[1], [2], [3], [4], [5], [6]], "set once, and no more sockets in later rounds")
        XCTAssertEqual(senders.map(\.sent.count), [6, 6, 6, 4, 4, 4])
        XCTAssertTrue(senders.allSatisfy { s in s.sent.allSatisfy { [$0.hop] == s.limits } })
        XCTAssertEqual(net.closes, [0, 0, 0, 0, 0, 0, 0])
        t.stop()
        XCTAssertTrue(net.areClosedOnce)
    }

    func testATimerCancelledTooLateChangesNothing() {
        let t = make()
        c.cancelsTooLate = true
        net.prepare = { [net] s in s.code = s.received == nil && net.run.count == 5 ? ENETUNREACH : 0 }
        start(t)
        c.advance()
        guard let first = net.sent.first else { return XCTFail("nothing sent") }
        net.hear(Packet.error(11, 0, first.packet, to: target, from: ip("198.51.100.1")))   // the next ping leaves, and fails
        c.flush()
        XCTAssertEqual(state, .failed(.unreachable(by: nil, .system(ENETUNREACH))))
        let n = got.all.count
        c.advance(5)
        XCTAssertEqual(got.all.count, n, "a trace that has failed stays so")
        XCTAssertTrue(net.areClosedOnce)

        net.prepare = { _ in }
        start(t)
        play { hop, _ in hop < 3 ? .router("198.51.100.\(hop)") : .target }
        XCTAssertEqual(state, .complete)
        let runs = net.runs
        t.setContinuous(true)
        t.setContinuous(false)
        c.advance()
        XCTAssertEqual(net.runs, runs, "switched off again at once")
        XCTAssertEqual(state, .complete)
        t.setContinuous(true)
        t.setContinuous(false)
        t.setContinuous(true)
        c.advance()
        XCTAssertEqual(net.runs, runs + 1)
        XCTAssertEqual(net.sent.map(\.hop), [1, 2, 3], "one round, not two")
        t.stop()
        XCTAssertTrue(net.areClosedOnce)
    }

    /// No name is looked up here: nobody wants it any more when its turn comes.
    func testNamesHaveThreadsOfTheirOwnAndAStoppedTraceAsksForNone() {
        XCTAssertFalse(NetTrace.nameThreads === NetLookup.threads)
        let asked = Box<Bool>(), names = Box<String?>()
        NetTrace.liveReverse(ip("127.0.0.1"), { asked.add(true); return false }) { names.add($0) }
        NetTrace.nameThreads.waitUntilAllOperationsAreFinished()
        XCTAssertEqual(asked.all.count, 1)
        XCTAssertEqual(names.all.count, 0)
    }

    func testAHopWithoutASocketOrLimitLeavesNothingOpen() {
        let t = make()
        net.refusesHop = 7
        start(t)
        play { hop, _ in .router("198.51.100.\(hop)") }
        XCTAssertEqual(state, .failed(.noSocket(EMFILE)))
        XCTAssertEqual(net.run.count, 7)
        XCTAssertTrue(net.areClosedOnce)
        net.refusesHop = nil
        net.prepare = { [net] s in s.takesHops = s.received != nil || net.run.count != 7 }
        start(t)
        play { hop, _ in .router("198.51.100.\(hop)") }
        XCTAssertEqual(state, .failed(.noHopLimit))
        XCTAssertEqual(net.run.count, 8)
        XCTAssertTrue(net.areClosedOnce)
        net.prepare = { _ in }
        start(t)
        play { hop, _ in hop < 3 ? .router("198.51.100.\(hop)") : .target }
        XCTAssertEqual(state, .complete)
        net.refusesHop = 2   // the rounds after a finished trace open their sockets anew
        let n = got.all.count
        t.setContinuous(true)
        c.advance()
        XCTAssertEqual(got.all.dropFirst(n).map(\.state), [.failed(.noSocket(EMFILE))])
        XCTAssertTrue(net.areClosedOnce)
        c.advance(3)
        t.stop()
        XCTAssertTrue(net.areClosedOnce, "stopped after it failed")
        XCTAssertEqual(net.runs, 4)
        XCTAssertEqual(c.waiting, 0)
    }

    /// The real sockets, to this Mac itself: those of the hops send, the one that hears gets the answers to all.
    func testOneRealSocketHearsForThoseThatOnlySend() throws {
        let done = XCTestExpectation(description: "two answers"), got = Box<UInt16>(), id = UInt16.random(in: 1 ... .max)
        done.expectedFulfillmentCount = 2
        done.assertForOverFulfill = false
        let here = ip("127.0.0.1")
        guard case let .success(ear) = NetLiveEchoSocket.open(false, { d in
            guard case let .reply(i, n, _)? = NetEcho.parse(d.bytes, isV6: false), i == id else { return }
            got.add(n)
            done.fulfill()
        }) else { throw XCTSkip("no ICMP socket here") }
        defer { ear.close() }
        for hop in 1...2 {
            guard case let .success(opened) = NetLiveEchoSocket.open(false, nil), let s = opened as? NetLiveEchoSocket else { return XCTFail("no second socket") }
            var room: Int32 = -1, size = socklen_t(4)
            XCTAssertEqual(getsockopt(s.fd, SOL_SOCKET, SO_RCVBUF, &room, &size), 0)
            XCTAssertEqual(room, 1, "nothing piles up in it")
            XCTAssertTrue(s.setHopLimit(hop))
            XCTAssertEqual(s.send(NetEcho.request(id, UInt16(hop), isV6: false), to: here), 0)
            s.close()
            var type: Int32 = -1
            XCTAssertFalse(getsockopt(s.fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type == SOCK_DGRAM, "still open")
            s.close()
            XCTAssertFalse(s.setHopLimit(hop))
            XCTAssertEqual(s.send([], to: here), EBADF)
        }
        guard XCTWaiter().wait(for: [done], timeout: 20) == .completed else { throw XCTSkip("this Mac does not answer itself") }
        XCTAssertEqual(got.all.sorted(), [1, 2])
    }

    func testNamesOnlyWhenAskedEachOnceAndGivenUpWithTheTrace() {
        let t = make()
        start(t)
        play { hop, _ in hop < 3 ? .router("198.51.100.1") : .target }   // one router at two hops
        XCTAssertEqual(named.all, [])
        t.setNames(true)
        t.setNames(true)
        c.advance()
        XCTAssertEqual(named.all, [ip("198.51.100.1"), target])
        names.all.first?("router\u{7}.example\n")
        c.flush()
        XCTAssertEqual(hops.map(\.names), [[ip("198.51.100.1"): "router.example"], [ip("198.51.100.1"): "router.example"], [:]])
        let n = got.all.count
        t.stop()
        names.all.last?("target.example")
        c.flush()
        XCTAssertEqual(got.all.count, n)
    }

    /// A name that waits for its turn is not asked for once the names are switched off, and is when they are wanted again.
    func testNamesSwitchedOffWhileTheyWaitForTheirTurn() {
        let turns = Box<@Sendable () -> Bool>()
        net.now = { [c] in c.now }
        let t = NetTrace(clock: c.clock, open: net.open, reverse: { [named] address, isWanted, _ in named.add(address); turns.add(isWanted) }, id: 0x4321, deliver: c.deliver)
        start(t)
        play { hop, _ in hop < 2 ? .router("198.51.100.1") : .target }
        t.setNames(true)
        t.setNames(false)
        c.advance()
        XCTAssertEqual(named.all, [], "off before they were handed to the queue")
        t.setNames(true)
        c.advance()
        XCTAssertEqual(named.all, [ip("198.51.100.1"), target])
        XCTAssertEqual(turns.all.map { $0() }, [true, true])
        t.setNames(false)
        XCTAssertEqual(turns.all.map { $0() }, [false, false], "off while they stood in the queue")
        t.setNames(true)
        c.advance()
        XCTAssertEqual(named.all.count, 4, "asked for again")
        XCTAssertEqual(turns.all.suffix(2).map { $0() }, [true, true])
        t.stop()
        XCTAssertFalse(turns.all.contains { $0() })
    }

    func testStopInEveryStateAndADroppedOwnerCloseOnce() {
        let route: (Int, Int) -> Answer? = { hop, _ in hop < 3 ? .router("198.51.100.\(hop)") : .target }
        var t: NetTrace? = make()
        guard let u = t else { return }
        start(u); u.stop(); c.advance(3)
        XCTAssertEqual(net.sockets.count, 0, "while starting")
        start(u); c.advance(); let n = got.all.count
        c.holds = true
        if let p = net.sent.first { net.hear(Packet.reply(p.packet, from: target)) }
        u.stop(); c.holds = false; c.advance(3)
        XCTAssertEqual(got.all.count, n, "while tracing")
        XCTAssertEqual(net.run.count, 5)
        XCTAssertTrue(net.areClosedOnce, "while tracing")
        start(u); play(route); u.stop()
        XCTAssertTrue(net.areClosedOnce, "complete")
        u.setContinuous(true); start(u); play(route); c.advance(1)
        XCTAssertEqual(state, .continuous)
        XCTAssertTrue(net.run.allSatisfy { $0.closes == 0 })
        u.stop(); u.stop()
        XCTAssertTrue(net.areClosedOnce, "continuous")
        net.refuses = EPERM
        start(u); c.advance()
        XCTAssertEqual(state, .failed(.noSocket(EPERM)))
        u.stop()
        XCTAssertEqual(c.waiting, 0)
        net.refuses = nil
        t = make()
        weak var gone = t
        t.map { start($0) }
        c.advance()
        t = nil
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(net.runs, 4)
        XCTAssertEqual(net.run.count, 5)
        XCTAssertTrue(net.areClosedOnce, "owner gone")
        XCTAssertEqual(c.waiting, 0)
    }
}

// MARK: - Whois

private final class FakeConnection: NetWhoisConnection, @unchecked Sendable {
    let address: NetAddress, port: UInt16
    var event: (@Sendable (NetWhoisEvent) -> Void)?, sent: [[UInt8]] = [], closes = 0
    init(_ a: NetAddress, _ p: UInt16) { address = a; port = p }
    func start(_ event: @escaping @Sendable (NetWhoisEvent) -> Void) { self.event = event }
    func send(_ bytes: [UInt8]) { sent.append(bytes) }
    func close() { closes += 1 }
}

private final class FakeWhoisNet: @unchecked Sendable {
    /// A name without an entry never gets an answer.
    var names: [String: NetResolved] = ["whois.iana.org": .success([ip("192.0.43.8")])]
    var asked: [String] = [], connections: [FakeConnection] = []
    var resolve: NetLookup.Resolver { { name, done in self.asked.append(name); if let a = self.names[name] { done(a) } } }
    var dial: NetWhois.Dialer { { a, p in let c = FakeConnection(a, p); self.connections.append(c); return c } }
}

final class NetWhoisTests: XCTestCase {
    private let c = FakeClock(), net = FakeWhoisNet(), got = Box<NetWhoisStep>()

    private func started(_ target: NetTarget = .name("example.com")) -> NetWhois {
        let w = NetWhois(clock: c.clock, resolve: net.resolve, dial: net.dial, deliver: c.deliver), got = self.got
        w.start(target) { got.add($0) }
        c.advance()
        return w
    }
    private func say(_ e: NetWhoisEvent...) {
        let k = net.connections.last
        for x in e { k?.event?(x) }
        c.advance()
    }
    private func answer(_ text: String) { say(.connected, .received(Array(text.utf8)), .ended) }
    private var finished: [NetWhoisAnswer]? { if case let .finished(a)? = got.all.last { a } else { nil } }
    private var problem: NetWhoisProblem? { got.all.compactMap { if case let .failed(_, p) = $0 { p } else { nil } }.last }
    private func assertAllClosed(line: UInt = #line) {
        XCTAssertEqual(net.connections.map(\.closes), net.connections.map { _ in 1 }, line: line)
        XCTAssertEqual(c.waiting, 0, line: line)
    }

    func testAReferralIsFollowedAndTheLaterAnswerComesFirst() {
        net.names["whois.example.net"] = .success([ip("192.0.43.9")])
        let w = started()
        XCTAssertEqual(net.connections.last?.port, 43)
        answer("domain: COM\r\nrefer:        Whois.Example.NET.\r\n")
        XCTAssertEqual(net.connections.map(\.address), [ip("192.0.43.8"), ip("192.0.43.9")])
        answer("the second")
        XCTAssertEqual(net.connections.map(\.sent), [[Array("example.com\r\n".utf8)], [Array("example.com\r\n".utf8)]])
        let one = NetWhoisAnswer(server: "whois.iana.org", text: "domain: COM\nrefer:        Whois.Example.NET.\n", problem: nil)
        let two = NetWhoisAnswer(server: "whois.example.net", text: "the second", problem: nil)
        XCTAssertEqual(got.all, [.connecting(to: "whois.iana.org"), .answer(one), .referred(by: "whois.iana.org", to: "whois.example.net"),
                                 .connecting(to: "whois.example.net"), .answer(two), .finished([two, one])])
        XCTAssertTrue(NetWhois.text([two, one]).hasPrefix("the second\n\nOriginal request to whois.iana.org:"))
        XCTAssertTrue(NetWhois.text([one, two, one]).contains("\n\nThe answer of whois.example.net before that:\n\nthe second\n\nOriginal request to whois.iana.org:"), "#3184")
        assertAllClosed()
        w.stop()
    }

    func testALoopEndsAndSixInARowAreCut() {
        let w = started()
        answer("whois: whois.iana.org\n")
        XCTAssertEqual(finished?.count, 1, "a server that names itself")
        XCTAssertTrue(problem == nil)
        for i in 1...8 { net.names["s\(i).example"] = .success([ip("192.0.43.\(10 + i)")]) }
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance()
        for i in 1...7 { answer("refer: s\(i).example\n") }
        XCTAssertEqual(net.asked, ["whois.iana.org", "whois.iana.org"] + (1...5).map { "s\($0).example" })
        XCTAssertEqual(problem, .tooManyReferrals)
        XCTAssertEqual(finished?.count, 6)
        assertAllClosed()
    }

    func testNoReferralToAnAddressThatIsNotPublicAlsoNotThroughAName() {
        let bad = ["10.0.0.1", "127.0.0.1", "169.254.1.1", "224.0.0.1", "0.0.0.0", "::1", "::", "fe80::1", "fd00::1", "ff02::1",
                   "::ffff:127.0.0.1", "64:ff9b::a00:1", "2002:c0a8:101::1"]
        var expected = 0
        for (i, a) in bad.enumerated() {
            net.names["n\(i).example"] = .success([ip(a)])
            for referral in [a.contains(":") ? "whois://[\(a)]:43" : a, "n\(i).example"] {
                let w = started()
                expected += 1
                answer("refer: \(referral)\n")
                XCTAssertEqual(net.connections.count, expected, "\(referral) \(a)")
                XCTAssertEqual(problem, .notPublic, "\(referral) \(a)")
                XCTAssertEqual(finished?.count, 1)
                w.stop()
            }
        }
        net.names["mixed.example"] = .success([ip("10.0.0.1"), ip("192.0.43.9")])
        let w = started()
        answer("refer: mixed.example\n")
        XCTAssertEqual(net.connections.last?.address, ip("192.0.43.9"), "only the public one")
        w.stop()
        assertAllClosed()
    }

    func testReferralsAreReadFromTheirLines() {
        XCTAssertTrue(NetWhois.referral("Domain Name: A\nRegistrar WHOIS Server:\nNOTICE: see whois: x\n") == nil)
        XCTAssertEqual(NetWhois.referral("   Registrar WHOIS Server: whois.a.example\n"), .server("whois.a.example"))
        // Three as they came from IANA, Verisign and ARIN on 2026-12-29.
        XCTAssertEqual(NetWhois.referral("refer:        whois.arin.net\n"), .server("whois.arin.net"))
        XCTAssertEqual(NetWhois.referral("   Registrar WHOIS Server: whois.iana.org\n"), .server("whois.iana.org"))
        XCTAssertEqual(NetWhois.referral("ReferralServer:  whois.ripe.net\n"), .server("whois.ripe.net"))
        XCTAssertEqual(NetWhois.referral("ReferralServer:  whois://whois.b.example\n"), .server("whois.b.example"))
        XCTAssertEqual(NetWhois.referral("ReferralServer:  whois://whois.b.example:43/\n"), .server("whois.b.example"))
        XCTAssertEqual(NetWhois.referral("refer: 2606:4700::1\n"), .server("2606:4700::1"))
        XCTAssertEqual(NetWhois.referral("refer: whois.b.example:4321\n"), .refused(.oddPort))
        XCTAssertEqual(NetWhois.referral("ReferralServer: rwhois://r.example:4321\n"), .refused(.notWhois))
        XCTAssertEqual(NetWhois.referral("refer: two words\n"), .refused(.notWhois))
        let w = started()
        answer("refer: whois.b.example:22\n")
        XCTAssertEqual(problem, .oddPort)
        XCTAssertEqual(net.connections.count, 1)
        w.stop()
    }

    func testSlowToConnectSlowToReadAndTheNextAddress() {
        net.names["whois.iana.org"] = .success([ip("192.0.43.8"), ip("192.0.43.9")])
        let w = started()
        c.advance(5)
        XCTAssertEqual(net.connections.map(\.address), [ip("192.0.43.8"), ip("192.0.43.9")])
        net.connections.first?.event?(.connected)   // of the one given up
        XCTAssertEqual(net.connections.first?.sent, [])
        c.advance(9.9)
        XCTAssertTrue(finished == nil)
        c.advance(0.1)
        XCTAssertEqual(problem, .slowToConnect)
        XCTAssertEqual(finished, [])
        assertAllClosed()
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance()
        say(.failed("Connection refused"))
        say(.failed("Connection refused"))
        XCTAssertEqual(problem, .cannotConnect("Connection refused"))
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance()
        say(.connected, .received(Array("refer: whois.b.example\n".utf8)))
        for _ in 0..<29 { c.advance(1); say(.received(Array("x".utf8))) }   // a drop at a time wins no time
        XCTAssertTrue(finished == nil || finished == [])
        c.advance(1)
        XCTAssertEqual(finished?.last?.problem, .slowToRead)
        XCTAssertEqual(net.asked, Array(repeating: "whois.iana.org", count: 3), "half an answer refers nowhere")
        net.names["whois.iana.org"] = nil   // the lookup itself hangs
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance(15)
        XCTAssertEqual(problem, .slowToConnect)
        assertAllClosed()
    }

    func testATimeoutThatComesTooLateDoesNotEndAConnection() {
        c.cancelsTooLate = true
        let w = started()
        c.advance(14)
        say(.connected)
        c.advance(2)
        XCTAssertTrue(problem == nil)
        say(.received(Array("domain: A\n".utf8)), .ended)
        XCTAssertEqual(finished?.last?.text, "domain: A\n")
        XCTAssertTrue(problem == nil)
        w.stop()
    }

    func testTooLongBrokenOffAndEmpty() {
        let w = started()
        say(.connected, .received([UInt8](repeating: 97, count: NetWhois.mostBytes)))
        XCTAssertTrue(finished == nil, "exactly 1 MB is not too long")
        say(.received([98]))
        XCTAssertEqual(finished?.last?.problem, .tooLong)
        XCTAssertEqual(finished?.last?.text.filter { $0 == "a" }.utf8.count, NetWhois.mostBytes)
        XCTAssertEqual(finished?.last?.text.split(separator: "\n").map(\.count).max(), NetText.longestLine, "#3184")
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance()
        say(.connected, .received(Array("half é".utf8.dropLast())), .failed("reset"))
        XCTAssertEqual(finished?.last, NetWhoisAnswer(server: "whois.iana.org", text: "half ", problem: .brokeOff))
        w.start(.name("example.com")) { [got] in got.add($0) }
        c.advance()
        say(.connected, .ended)
        XCTAssertEqual(problem, .noAnswer)
        XCTAssertEqual(finished, [])
        assertAllClosed()
    }

    func testAnAnswerIsPlainText() {
        XCTAssertEqual(NetText.decode([0x4d, 0xfc, 0x6c, 0x6c, 0x65, 0x72, 0x85, 0x0a]), "Müller\n", "Latin-1, its control character gone")
        XCTAssertEqual(NetText.decode(Array("Müller".utf8)), "Müller")
        let line = String(repeating: "a", count: NetText.longestLine)
        XCTAssertTrue(NetText.clean(line + "\r\n" + line + "\u{1b}\n" + line + "b\tc") == line + "\n" + line + "\n" + line + "\nb\tc", "#3184: only a longer line is broken")
        let mark = "\u{301}", all = String(repeating: mark, count: NetText.mostMarks)
        XCTAssertTrue(NetText.clean("e" + all + mark + mark + "e" + mark) == "e" + all + "e" + mark, "#3184: more marks on one letter than any writing has")
        XCTAssertTrue(NetText.clean("e" + all + "\u{200D}" + mark) == "e" + all + "\u{200D}", "a joiner begins no new letter")
        XCTAssertEqual(NetText.decode(Array("a\r\nb\rc\n\td\u{1b}[31m\0\u{7f}\u{9b}\u{202e}e\u{2066}<b>".utf8)), "a\nb\nc\n\td[31me<b>")
    }

    func testOnlyOneVisibleLineIsEverSent() {
        for s in ["a\r\nb", "a\nb", "a b", "a\0", "", "é"] {
            let w = started(.name(s))
            XCTAssertEqual(got.all.suffix(2), [.failed(server: nil, .notAnAddressOrName), .finished([])], s)
            w.stop()
        }
        XCTAssertEqual(net.connections.count, 0)
        XCTAssertEqual(net.asked, [])
        XCTAssertEqual(NetWhois.query(.address(ip("fe80::1%lo0"))), Array("fe80::1\r\n".utf8))
    }

    func testStopFromEveryStateAndADroppedOwner() {
        let w = NetWhois(clock: c.clock, resolve: net.resolve, dial: net.dial, deliver: c.deliver), got = self.got
        w.start(.name("example.com")) { got.add($0) }
        w.stop()
        c.advance(60)
        XCTAssertEqual(net.asked, [], "while starting")
        XCTAssertEqual(got.all, [])
        w.start(.name("example.com")) { got.add($0) }
        c.advance()
        w.stop()   // while connecting
        w.start(.name("example.com")) { got.add($0) }
        c.advance()
        say(.connected)
        let n = got.all.count
        net.connections.last?.event?(.received([97]))
        net.connections.last?.event?(.ended)
        w.stop()   // while its text is made
        c.advance(60)
        say(.received([97]), .ended)
        XCTAssertEqual(got.all.count, n)
        var o: NetWhois? = started()
        weak var gone = o
        say(.connected)
        o = nil
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(net.connections.count, 3)
        assertAllClosed()
    }

    /// The one real connection: to a server of this row on 127.0.0.1.
    func testARealConnectionToAServerOfOurOwn() throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: p), queue = DispatchQueue(label: "test.whois")
        let ready = expectation(description: "listening"), done = expectation(description: "finished"), asked = Box<Data>()
        ready.assertForOverFulfill = false
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { k in
            k.start(queue: queue)
            k.receive(minimumIncompleteLength: 1, maximumLength: 1000) { data, _, _, _ in
                asked.add(data ?? Data())
                k.send(content: Data("domain: EXAMPLE\r\n".utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        wait(for: [ready], timeout: 20)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let w = NetWhois(clock: .live(), resolve: net.resolve, dial: { _, _ in NetLiveWhoisConnection.dial(ip("127.0.0.1"), port) })
        w.start(.name("example.com")) { [got] in
            got.add($0)
            if case .finished = $0 { done.fulfill() }
        }
        wait(for: [done], timeout: 40)
        XCTAssertEqual(asked.all, [Data("example.com\r\n".utf8)])
        XCTAssertEqual(finished, [NetWhoisAnswer(server: "whois.iana.org", text: "domain: EXAMPLE\n", problem: nil)])
        w.stop()
    }
}
