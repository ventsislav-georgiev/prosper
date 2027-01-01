import Darwin
import os
import XCTest
@testable import ProcessHelperCore
@testable import ProcessHelperService
@testable import StatsCore

/// #3650: connections as the kernel writes them, made up; one pair is real.
enum SocketBlock {
    static func put<Number: FixedWidthInteger>(_ value: Number, _ at: Int, in bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { for (n, byte) in $0.enumerated() { bytes[at + n] = byte } }
    }
    static func record(_ kind: UInt32, _ length: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: (length + 7) / 8 * 8)
        put(UInt32(length), 0, in: &bytes)
        put(kind, 4, in: &bytes)
        return bytes
    }
    /// The last four bytes of an address, or all of it.
    static func address(_ text: String) -> [UInt8] {
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET, text, &four) == 1 { return [UInt8](repeating: 0, count: 12) + withUnsafeBytes(of: four) { Array($0) } }
        XCTAssertEqual(inet_pton(AF_INET6, text, &six), 1, text)
        return withUnsafeBytes(of: six) { Array($0) }
    }
    struct Made {
        var generation: UInt64 = 1, pid: UInt32 = 77, user: UInt32 = 65, state: UInt32 = 4, versions: UInt8 = 1, transport: UInt32 = 6
        var local = ("192.0.2.10", UInt16(50_001)), remote = ("198.51.100.4", UInt16(443))
        /// Of the sequence numbers: the first one of the other end and the next expected.
        var first: UInt32 = 1_000, next: UInt32 = 1_001
        /// Bytes in and out, for each of the four kinds.
        var traffic: [(UInt64, UInt64)] = [(0, 0), (0, 0), (0, 0), (0, 0)]
        /// #3678: the id of the connection, whom it is used for, and the last number that was answered.
        var connection: UInt64 = 1, delegate: UInt32 = 0, answered: UInt32 = 1_001

        var parts: [[UInt8]] {
            var ends = record(16, 104), owner = record(1, 104), traffic = record(8, 136), tcp = record(32, 204)
            put(remote.1.bigEndian, 16, in: &ends)
            put(local.1.bigEndian, 18, in: &ends)
            ends[44] = versions
            put(connection, 28, in: &ends)
            put(delegate, 72, in: &owner)
            put(answered, 180, in: &tcp)
            ends.replaceSubrange(48..<64, with: address(remote.0))
            ends.replaceSubrange(64..<80, with: address(local.0))
            put(transport, 36, in: &owner)
            put(user, 64, in: &owner)
            put(pid, 68, in: &owner)
            put(generation, 76, in: &owner)
            for (n, one) in self.traffic.enumerated() {
                put(one.0, 16 + n * 32, in: &traffic)
                put(one.1, 32 + n * 32, in: &traffic)
            }
            put(state, 36, in: &tcp)
            put(first, 76, in: &tcp)
            put(next, 80, in: &tcp)
            return [ends, owner, record(2, 32), record(4, 32), traffic, tcp]
        }
        var data: Data { Data(parts.joined()) }
    }
    static func made(_ change: (inout Made) -> Void = { _ in }) -> Made {
        var one = Made()
        change(&one)
        return one
    }
}

final class SocketListTests: XCTestCase {
    private func read(_ change: (inout SocketBlock.Made) -> Void) throws -> SocketRecord {
        let list = SocketList([SocketBlock.made(change).data])
        XCTAssertEqual(list.wrong, 0)
        return try XCTUnwrap(list.all.first)
    }

    func testEachRecordIsRead() throws {
        let one = try read {
            $0.traffic = [(6_052, 10_000), (1, 20), (2, 300), (3, 4_000)]
            $0.next = 4_001
        }
        XCTAssertEqual([one.pid, Int32(one.userID)], [77, 65])
        XCTAssertEqual(one.generation, 1)
        XCTAssertEqual(one.socket.local, .init(host: "192.0.2.10", port: 50_001))
        XCTAssertEqual(one.socket.remote, .init(host: "198.51.100.4", port: 443))
        XCTAssertEqual(one.socket.family, .ipv4)
        XCTAssertEqual(one.socket.tcp, .established)
        XCTAssertEqual(one.sent, 14_320, "all four kinds of traffic")
        XCTAssertEqual(one.received, 3_000, "not the 6,058 that are counted twice")

        let waits = try read { ($0.versions, $0.state, $0.local, $0.remote, $0.first, $0.next) = (3, 1, ("::", 22), ("::", 0), 0, 0) }
        XCTAssertEqual(waits.socket.local, .init(host: "::", port: 22, isAny: true))
        XCTAssertTrue(waits.socket.remote == nil)
        XCTAssertEqual(waits.socket.tcp, .listen)
        XCTAssertEqual(waits.received, 0)

        let zoned = try read { ($0.versions, $0.local, $0.remote) = (2, ("fe80:1::1", 5), ("fe80:1::1", 6)) }
        XCTAssertEqual(zoned.socket.remote, .init(host: "fe80::1", port: 6, zone: "lo0"))
        XCTAssertEqual(zoned.socket.family, .ipv6)
    }

    func testReceivedBytes() throws {
        XCTAssertEqual(try read { ($0.first, $0.next) = (.max - 9, 91) }.received, 100, "the numbers go round")
        XCTAssertEqual(try read { ($0.state, $0.next) = (5, 1_102) }.received, 100, "the end takes a number too")
        let large = try read { ($0.traffic[0].0, $0.next) = (1 << 32, 1_101) }
        XCTAssertTrue(large.received == nil, "it may be 100, or 4 GB more")
        XCTAssertEqual(large.receivedLow, 100)
    }

    /// Each of them beside a right one, which stays.
    func testWhatIsWrongIsLeftOutAndCounted() {
        let right = SocketBlock.made(), parts = right.parts
        func joined(_ change: (inout [[UInt8]]) -> Void) -> Data {
            var all = parts
            change(&all)
            return Data(all.joined())
        }
        func number(_ part: Int, _ at: Int, _ value: UInt32) -> Data { joined { SocketBlock.put(value, at, in: &$0[part]) } }
        let wrong: [(String, Data)] = [
            ("nothing", Data()), ("four bytes", Data([8, 0, 0, 0])), ("cut in a record", Data(right.data.dropLast(8))), ("cut, and no multiple of 8", Data(right.data.dropLast(5))),
            ("length 0", number(2, 0, 0)), ("length 7", number(2, 0, 7)), ("longer than all", number(5, 0, .max)), ("another length", number(5, 0, 200)), ("unknown kind", number(3, 4, 64)), ("kind 0", number(3, 4, 0)),
            ("twice", joined { $0.append($0[1]) }), ("another one first", joined { $0.swapAt(0, 1) }), ("no owner", joined { $0.remove(at: 1) }),
            ("no traffic", joined { $0.remove(at: 4) }), ("no state", joined { $0.removeLast() }), ("only the ends", Data(parts[0])),
            ("state 11", SocketBlock.made { $0.state = 11 }.data), ("state -1", SocketBlock.made { $0.state = .max }.data), ("pid -1", SocketBlock.made { $0.pid = .max }.data),
            ("no version", SocketBlock.made { $0.versions = 4 }.data), ("UDP", SocketBlock.made { $0.transport = 17 }.data), ("no number of its own", SocketBlock.made { $0.generation = 0 }.data),
            ("bytes in over the top", SocketBlock.made { $0.traffic[0].0 = .max; $0.traffic[1].0 = 1 }.data), ("bytes out over the top", SocketBlock.made { $0.traffic[2].1 = .max; $0.traffic[3].1 = 1 }.data),
        ]
        for (name, data) in wrong {
            let list = SocketList([data, right.data])
            XCTAssertEqual(list.wrong, 1, name)
            XCTAssertEqual(list.all.map(\.generation), [1], name)
        }
        XCTAssertEqual(SocketList([right.data, right.data]).wrong, 1, "the same socket twice")
        // A part of a larger block: its first byte has another number.
        XCTAssertEqual(SocketList([(Data([1, 2, 3]) + right.data).dropFirst(3)]).all.count, 1)
        for length in stride(from: 0, to: right.data.count, by: 1) { XCTAssertEqual(SocketList([right.data.prefix(length)]).wrong, 1, "\(length)") }
    }

    func testFiveThousand() {
        let all = (1...5_000).map { n in SocketBlock.made { ($0.generation, $0.pid) = (UInt64(n), UInt32(n % 200)) }.data }
        // Of this thread alone, so that a busy Mac changes nothing.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), list = SocketList(all), cost = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        XCTAssertEqual(list.all.count, 5_000)
        XCTAssertLessThan(cost, 5)
        print("#3650: 5,000 connections \(Int(cost * 1_000)) ms")
    }

    /// This process' own, through the kernel and the helper's own way to split them. A plain user gets those of the asking process.
    func testARealPairInThisProcess() throws {
        guard #available(macOS 27, *) else { throw XCTSkip("measured on macOS 27") }
        func with(_ port: UInt16, _ call: (UnsafePointer<sockaddr>) -> Int32) -> Int32 {
            var one = sockaddr_in()
            (one.sin_len, one.sin_family, one.sin_port, one.sin_addr.s_addr) = (16, sa_family_t(AF_INET), port.bigEndian, inet_addr("127.0.0.1"))
            return withUnsafePointer(to: one) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, call) }
        }
        func port(_ socket: Int32) -> UInt16 {
            var one = sockaddr_in(), size = socklen_t(16)
            _ = withUnsafeMutablePointer(to: &one) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &size) } }
            return UInt16(bigEndian: one.sin_port)
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0), near = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener); close(near) }
        XCTAssertEqual(with(0) { Darwin.bind(listener, $0, 16) }, 0)
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertEqual(with(port(listener)) { connect(near, $0, 16) }, 0)
        let far = accept(listener, nil, nil)
        defer { close(far) }
        func send(_ count: Int, _ from: Int32, _ to: Int32) -> Bool {
            var bytes = [UInt8](repeating: 1, count: count), got = 0
            guard write(from, &bytes, count) == count else { return false }
            while got < count { let n = Darwin.read(to, &bytes, count - got); guard n > 0 else { return false }; got += n }
            return true
        }
        XCTAssertTrue(send(10_000, near, far) && send(3_000, far, near))

        var size = 0
        XCTAssertEqual(sysctlbyname("net.inet.tcp.pcblist_n", nil, &size, nil, 0), 0)
        var block = [UInt8](repeating: 0, count: size + 65_536)
        size = block.count
        XCTAssertEqual(sysctlbyname("net.inet.tcp.pcblist_n", &block, &size, nil, 0), 0)
        let limits = HelperCall.Name.connections.limits
        var frame = HelperFrame.Writer(limits)
        XCTAssertEqual(block.withUnsafeBytes { ProcessHelperReads.split(UnsafeRawBufferPointer(rebasing: $0.prefix(size)), &frame) }, 0)
        let list = SocketList(try XCTUnwrap(HelperFrame.read(frame.data, limits)).entries)
        if list.all.isEmpty, list.wrong == 0 { throw XCTSkip("macOS gives a plain user none") }
        XCTAssertEqual(list.wrong, 0)
        let one = try XCTUnwrap(list.all.first { $0.socket.local?.port == port(near) }), other = try XCTUnwrap(list.all.first { $0.socket.remote?.port == port(near) })
        XCTAssertEqual([one.sent, one.received, other.sent, other.received], [10_000, 3_000, 3_000, 10_000])
        XCTAssertEqual([one.pid, other.pid], [getpid(), getpid()])
        XCTAssertEqual(one.userID, getuid())
        XCTAssertEqual([one.socket.tcp, other.socket.tcp], [.established, .established])
        XCTAssertEqual(one.socket.remote, .init(host: "127.0.0.1", port: port(listener)))
        XCTAssertNotEqual(one.generation, other.generation)
        XCTAssertTrue(list.all.contains { $0.socket.local?.port == port(listener) && $0.socket.tcp == .listen && $0.socket.remote == nil })
    }
}

/// The helper, made up: it can hold its answer, and its clock goes by hand.
final class SocketFeed: @unchecked Sendable {
    private struct Now {
        var isOn = true, isHeld = false, time = 100.0, asked: [UInt32] = [], out = 0, most = 0, news = 0
        var answer: ProcessHelperAnswer? = ProcessHelperAnswer(result: 0)
        var programs: [Int32: (String, UInt32)] = [77: ("namer", 65), 78: ("syncer", 501)], started = 10
    }
    private let now = OSAllocatedUnfairLock(initialState: Now())

    var isOn: Bool { get { now.withLock { $0.isOn } } set { now.withLock { $0.isOn = newValue } } }
    var isHeld: Bool { get { now.withLock { $0.isHeld } } set { now.withLock { $0.isHeld = newValue } } }
    var time: Double { get { now.withLock { $0.time } } set { now.withLock { $0.time = newValue } } }
    var answer: ProcessHelperAnswer? { get { now.withLock { $0.answer } } set { now.withLock { $0.answer = newValue } } }
    var started: Int { get { now.withLock { $0.started } } set { now.withLock { $0.started = newValue } } }
    var asked: [UInt32] { now.withLock { $0.asked } }
    /// So many questions were out at one time.
    var most: Int { now.withLock { $0.most } }
    var news: Int { now.withLock { $0.news } }
    func end(_ pid: Int32) { now.withLock { $0.programs[pid] = nil } }
    func give(_ all: [SocketBlock.Made], isCut: Bool = false) { answer = ProcessHelperAnswer(result: 0, entries: all.map(\.data), isCut: isCut) }

    var source: ProcessHelperSource {
        ProcessHelperSource(isOn: { self.isOn }, numbers: { nil }, page: { call, values in
            self.now.withLock { $0.asked.append(call + UInt32(values.count) * 100); $0.out += 1; $0.most = max($0.most, $0.out) }
            while self.isHeld { try? await Task.sleep(for: .milliseconds(1)) }
            return self.now.withLock { $0.out -= 1; return $0.answer }
        }, end: {}, now: { self.time })
    }
    var book: SocketListBook {
        SocketListBook(source, .init(program: { pid in
            self.now.withLock { now in
                now.programs[pid].map { (FlowProgram(id: ProcessIdentity(pid: pid, startSeconds: now.started, startMicroseconds: 0), name: $0.0, path: "/usr/libexec/\($0.0)", user: "user\($0.1)"), $0.1) }
            }
        }, ownUser: 501, wall: { Date(timeIntervalSince1970: 1_000) }))
    }
    func next(_ book: SocketListBook, isPressed: Bool = false) { book.next(isPressed: isPressed) { self.now.withLock { $0.news += 1 } } }
}

final class SocketListBookTests: XCTestCase {
    private func settle(_ book: SocketListBook) async { await eventually("the answer") { !book.isAsking } }
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(isSo(), what)
    }

    func testEverySecondReadingAndNeverTwoAtOnce() async {
        let feed = SocketFeed(), book = feed.book
        XCTAssertEqual(book.now, .late)
        feed.isHeld = true
        feed.next(book)
        for _ in 0..<4 { feed.time += 5; feed.next(book) }
        await eventually("asked") { feed.asked.count == 1 }
        feed.isHeld = false
        await settle(book)
        XCTAssertEqual(feed.asked, [9], "the call connections, without a value")
        feed.time += 5
        feed.next(book)
        await settle(book)
        XCTAssertEqual(feed.asked.count, 2)
        feed.time += 1
        feed.next(book)
        feed.time += 0.4
        feed.next(book)
        XCTAssertFalse(book.isAsking, "the second reading, but too soon")
        feed.time += 0.2
        feed.next(book)
        await settle(book)
        XCTAssertEqual(feed.asked.count, 3)
        feed.time += 5
        feed.next(book)
        XCTAssertFalse(book.isAsking, "the first reading after it")
        feed.next(book, isPressed: true)
        await settle(book)
        XCTAssertEqual(feed.asked.count, 4)
        XCTAssertEqual(feed.most, 1)
    }

    func testOnlyOthersWithTheirUserAndRates() async throws {
        let feed = SocketFeed(), book = feed.book
        let mine = SocketBlock.made { ($0.generation, $0.pid) = (2, 78) }, ended = SocketBlock.made { ($0.generation, $0.pid) = (3, 79) }
        feed.give([SocketBlock.made(), mine, ended])
        feed.next(book)
        await settle(book)
        let first = try XCTUnwrap(book.now.given), flow = try XCTUnwrap(first.flows.first)
        XCTAssertEqual(first.flows.count, 1, "one is this person's own, one has ended")
        XCTAssertEqual(flow.program.user, "user65")
        XCTAssertEqual(flow.program.name, "namer")
        XCTAssertEqual(first.rates, [:])

        // More than 4 GB before: how many came is not known, how fast is.
        feed.time += 2
        feed.give([SocketBlock.made { ($0.traffic[0], $0.next) = ((1 << 33, 500), 5_001) }, mine])
        feed.next(book, isPressed: true)
        await settle(book)
        let second = try XCTUnwrap(book.now.given)
        XCTAssertEqual(second.flows.first?.id, flow.id)
        XCTAssertTrue(second.flows.first?.received == nil)
        XCTAssertEqual(second.rates, [flow.id: FlowRates(received: 2_000, sent: 250)])

        book.rest()
        feed.time += 2
        feed.next(book)
        await settle(book)
        XCTAssertEqual(book.now.given?.rates, [:], "nobody looked in between")

        feed.started = 2_000
        feed.time += 2
        feed.next(book, isPressed: true)
        await settle(book)
        XCTAssertEqual(book.now.given?.flows.count, 0, "a program that began after the question has the number of an ended one")
    }

    func testOffRefusedAndTooMany() async {
        let feed = SocketFeed(), book = feed.book
        func ask(after seconds: Double = 2) async {
            feed.time += seconds
            feed.next(book, isPressed: true)
            await settle(book)
        }
        feed.answer = ProcessHelperAnswer(result: 8)
        await ask()
        XCTAssertEqual(book.now, .late, "too early is no refusal")
        XCTAssertEqual(feed.news, 0)
        feed.answer = ProcessHelperAnswer(result: 5)
        await ask()
        XCTAssertEqual(book.now, .refused)
        XCTAssertEqual(feed.news, 1)
        await ask()
        XCTAssertEqual(feed.news, 1, "still the same")
        feed.give([SocketBlock.made()])
        await ask()
        XCTAssertEqual(book.now.given?.flows.count, 1)
        feed.answer = nil
        await ask()
        await ask()
        XCTAssertEqual(book.now.given?.flows.count, 1, "a missed answer or two")
        await ask(after: 11)
        XCTAssertEqual(book.now, .refused)
        feed.give([SocketBlock.made()], isCut: true)
        await ask()
        XCTAssertEqual(book.now, .tooMany)
        feed.give([SocketBlock.made { $0.state = 99 }])
        await ask()
        XCTAssertEqual(book.now, .refused, "nothing of it can be read")
        feed.give([SocketBlock.made(), SocketBlock.made { $0.generation = 0 }])
        await ask()
        XCTAssertEqual(book.now.given?.wrong, 1)

        // Off while an answer is on its way, and on again: that answer is not taken.
        let asked = feed.asked.count
        feed.isHeld = true
        feed.time += 2
        feed.next(book, isPressed: true)
        await eventually("asked") { feed.asked.count == asked + 1 }
        feed.isOn = false
        XCTAssertEqual(book.now, .off)
        feed.next(book, isPressed: true)
        feed.isOn = true
        XCTAssertEqual(book.now, .late)
        feed.isHeld = false
        await settle(book)
        XCTAssertEqual(book.now, .late)
        XCTAssertEqual(feed.asked.count, asked + 1, "off: not asked")
    }

    func testTheSameConnectionStandsOnce() {
        func flow(_ id: String, _ user: String?, _ local: UInt16, _ remote: UInt16?) -> NetFlow {
            NetFlow(id: id, program: FlowProgram(id: ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 0), name: id, user: user),
                    socket: ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "127.0.0.1", port: local), remote: remote.map { .init(host: "127.0.0.1", port: $0) }))
        }
        let own = FlowReading([flow("own", nil, 1, 2), flow("own waits", nil, 9, nil)], time: 5)
        let others = SocketsGiven(flows: [flow("same", "root", 1, 2), flow("its other end", "root", 2, 1), flow("waits", "root", 9, nil)], rates: [:], wrong: 0)
        XCTAssertEqual(own.with(others).flows.map(\.id), ["own", "own waits", "its other end", "waits"])
        XCTAssertEqual(own.with(nil), own)
    }
}
