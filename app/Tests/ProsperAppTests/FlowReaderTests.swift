import Darwin
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3374: made-up connections, and real ones only between two ends in this process.
final class FlowReaderTests: XCTestCase {
    private static let words = FlowWords(keys: Dictionary(uniqueKeysWithValues: NetStatistics.Key.allCases.map { ($0, $0.rawValue) }),
                                         states: Dictionary(uniqueKeysWithValues: NetStatistics.states.map { ($0.name, $0.state) }))
    /// As macOS 27.3 gave it for a pair on 127.0.0.1.
    private func text(_ local: String = "1002c8ae7f0000010000000000000000", _ remote: String? = "1002c8af7f0000010000000000000000", provider: String = "TCP", state: String? = "Established") -> [String: Any] {
        func data(_ hex: String) -> Data { Data(stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) }) }
        var all: [String: Any] = ["PID": NSNumber(value: 412), "RxBytes": NSNumber(value: 1_000), "TxBytes": NSNumber(value: 20), "Provider": provider, "StartAbsoluteTime": NSNumber(value: 77), "Local": data(local)]
        all["Remote"] = remote.map(data)
        all["TCPState"] = state
        return all
    }
    private static func raw(_ pid: Int32, _ key: String, received: UInt64? = 1, sent: UInt64? = 2) -> RawFlow {
        RawFlow(pid: pid, socket: ProcessSocket(family: .ipv4, kind: .tcp), received: received, sent: sent, key: key)
    }
    private static func program(_ pid: Int32) -> FlowProgram { FlowProgram(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), name: "p\(pid)") }

    func testWhatTheFrameworkSaysOfOne() throws {
        let one = try XCTUnwrap(Self.words.flow(text()))
        XCTAssertEqual(one.socket.local, .init(host: "127.0.0.1", port: 51_374))
        XCTAssertEqual(one.socket.remote, .init(host: "127.0.0.1", port: 51_375))
        XCTAssertTrue(one.pid == 412 && one.received == 1_000 && one.sent == 20 && one.socket.tcp == .established && one.socket.kind == .tcp && one.socket.family == .ipv4)

        let listens = try XCTUnwrap(Self.words.flow(text("1c1e01bb" + String(repeating: "0", count: 48), "1c1e" + String(repeating: "0", count: 52), state: "Listen")))
        XCTAssertEqual(listens.socket.local, .init(host: "::", port: 443, isAny: true))
        XCTAssertTrue(listens.socket.remote == nil && listens.socket.tcp == .listen && listens.socket.family == .ipv6)
        let link = try XCTUnwrap(Self.words.flow(text("1c1e01bb00000000" + "fe800000000000000000000000000001" + "01000000", nil, provider: "UDP", state: nil)))
        XCTAssertEqual(link.socket.local, .init(host: "fe80::1", port: 443, zone: "lo0"), "with its interface")
        XCTAssertTrue(link.socket.kind == .udp && link.socket.tcp == nil)
        XCTAssertTrue(Self.words.flow(text(state: "Another"))?.socket.tcp == nil, "a state that nobody knows is not told")
        XCTAssertNotEqual(Self.words.flow(text(provider: "UDP"))?.key, Self.words.flow(text("1002c8ae7f0000010000000000000000", "1002c8b07f0000010000000000000000", provider: "UDP"))?.key, "one UDP socket, two others")
        XCTAssertEqual(Self.words.flow(text())?.key, Self.words.flow(text("1002c8ae7f0000010000000000000000", nil, state: "Closed"))?.key, "its other end came later")

        for wrong in [text(provider: "Route"), text(""), text("1002"), text("1001" + String(repeating: "0", count: 28)), text("1c1e01bb00000000")] { XCTAssertTrue(Self.words.flow(wrong) == nil) }
        var nobody = text()
        nobody["PID"] = nil
        XCTAssertTrue(Self.words.flow(nobody) == nil)
    }

    func testEachMissingSymbolGivesTheFrameworkUp() {
        let word = UnsafeMutablePointer<CFString>.allocate(capacity: 1)
        word.initialize(to: "made-up" as CFString)
        defer { word.deinitialize(count: 1); word.deallocate() }
        XCTAssertTrue(NetStatistics { _ in UnsafeMutableRawPointer(word) } != nil)
        XCTAssertEqual(NetStatistics.symbols.count, 26)
        for missing in NetStatistics.symbols { XCTAssertTrue(NetStatistics { $0 == missing ? nil : UnsafeMutableRawPointer(word) } == nil, missing) }
    }

    func testWithoutTheFrameworkTheOpenFilesTell() {
        let opened = [Self.raw(1, "a", received: 7)], names: @Sendable (Int32) -> FlowProgram? = { [program = Self.program(1)] _ in program }
        for counted in [nil, []] as [[RawFlow]?] {
            let reading = FlowReader(FlowSource(counted: { counted }, opened: { opened }, program: names)).read()
            XCTAssertEqual(reading.flows.count, 1)
            XCTAssertFalse(reading.isCounted)
            XCTAssertTrue(reading.flows.allSatisfy { $0.received == nil && $0.sent == nil }, "no bytes, not 0")
        }
        let both = FlowReader(FlowSource(counted: { [Self.raw(1, "a"), Self.raw(1, "b")] }, opened: { XCTFail("asked for nothing"); return [] }, program: names)).read()
        XCTAssertTrue(both.isCounted && both.flows.map(\.received) == [1, 1])
        XCTAssertTrue(FlowReader(FlowSource(counted: { [] }, opened: { [] }, program: names)).read().isCounted, "there is nothing, and nothing is missing")
    }

    func testOthersAreLeftOutAndEachHasItsOwnName() {
        let all = [Self.raw(5, "a"), Self.raw(6, "a"), Self.raw(5, "a"), Self.raw(5, "b"), Self.raw(6, "b")], mine = Self.program(5)
        let reader = FlowReader(FlowSource(counted: { all }, opened: { [] }, program: { $0 == 5 ? mine : nil }))
        let ids = reader.read().flows.map(\.id)
        XCTAssertEqual(ids.count, 3, "6 belongs to somebody else")
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(ids, reader.read().flows.map(\.id), "the same in the next reading")
        XCTAssertTrue(FlowFiles.program(1) == nil, "root's")
        XCTAssertEqual(FlowFiles.program(getpid())?.id.pid, getpid())
    }

    func testRates() {
        func reading(_ time: Double, _ bytes: [String: (UInt64, UInt64)?]) -> FlowReading {
            FlowReading(bytes.map { NetFlow(id: $0.key, program: Self.program(1), socket: ProcessSocket(family: .ipv4), received: $0.value?.0, sent: $0.value?.1) }, time: time)
        }
        var book = FlowRateBook()
        XCTAssertEqual(book.take(reading(10, ["a": (1_000, 0), "b": (5, 5), "c": nil])), [:])
        let first = book.take(reading(12, ["a": (3_000, 10), "b": (4, 5), "c": nil, "new": (9, 9)]))
        XCTAssertEqual(first, ["a": FlowRates(received: 1_000, sent: 5)], "fewer bytes than before are no rate")
        XCTAssertEqual(book.take(reading(12.1, ["a": (9_000, 10)])), first, "too soon")
        XCTAssertEqual(book.take(reading(14, ["a": (3_000, 10)])), ["a": FlowRates(received: 0, sent: 0)])
        XCTAssertEqual(book.take(reading(13, ["a": (4_000, 10)])), [:], "the clock went back")
    }

    func testNamesAreAskedForOnceAndForgotten() throws {
        final class Desk: @unchecked Sendable {
            let lock = NSLock()
            var all: [(NetAddress, () -> Bool, (String?) -> Void)] = [], news = 0
        }
        let desk = Desk(), one = try XCTUnwrap(NetAddress("192.0.2.4")), two = try XCTUnwrap(NetAddress("192.0.2.5"))
        let names = FlowNames { address, isWanted, done in desk.lock.withLock { desk.all.append((address, isWanted, done)) } }
        func want(_ all: Set<NetAddress>) -> [NetAddress: FlowNames.Name] { names.want(all) { desk.lock.withLock { desk.news += 1 } } }
        XCTAssertEqual(want([one]), [one: .asking])
        _ = want([one])
        XCTAssertEqual(desk.all.map(\.0), [one], "once")
        desk.all.first?.2("api.example.com")
        XCTAssertTrue(want([one, two]) == [one: .found("api.example.com"), two: .asking] && desk.news == 1)
        desk.all.last?.2(nil)
        XCTAssertEqual(want([two]), [two: .nameless], "the other one is forgotten")

        XCTAssertEqual(want([one]), [one: .asking])
        let old = try XCTUnwrap(desk.all.last)
        XCTAssertTrue(old.1())
        names.rest()
        XCTAssertFalse(old.1(), "nobody looks: it is not asked")
        old.2("late.example.com")
        XCTAssertEqual(want([one]), [one: .asking], "a late answer counts for nothing")
        desk.all.last?.2("api.example.com")
        names.rest()
        XCTAssertEqual(want([one]), [one: .found("api.example.com")], "what is known stays")
        names.forget()
        XCTAssertEqual(want([one]), [one: .asking])
    }

    /// Both ways see the same pair of this process.
    func testARealPairInThisProcess() throws {
        func address(_ port: UInt16) -> sockaddr_in {
            var one = sockaddr_in()
            (one.sin_len, one.sin_family, one.sin_port, one.sin_addr.s_addr) = (16, sa_family_t(AF_INET), port.bigEndian, inet_addr("127.0.0.1"))
            return one
        }
        func with(_ one: sockaddr_in, _ call: (UnsafePointer<sockaddr>) -> Int32) -> Int32 {
            withUnsafePointer(to: one) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, call) }
        }
        func port(_ socket: Int32) -> UInt16 {
            var one = sockaddr_in(), size = socklen_t(16)
            _ = withUnsafeMutablePointer(to: &one) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &size) } }
            return UInt16(bigEndian: one.sin_port)
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0), near = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener); close(near) }
        XCTAssertEqual(with(address(0)) { Darwin.bind(listener, $0, 16) }, 0)
        XCTAssertEqual(listen(listener, 1), 0)
        XCTAssertEqual(with(address(port(listener))) { connect(near, $0, 16) }, 0)
        let far = accept(listener, nil, nil)
        defer { close(far) }
        var bytes = [UInt8](repeating: 1, count: 1_000)
        XCTAssertEqual(write(near, &bytes, 1_000), 1_000)
        var got = 0
        while got < 1_000 { let n = Darwin.read(far, &bytes, 1_000 - got); guard n > 0 else { return XCTFail("the pair") }; got += n }

        let files = FlowFiles.flows(of: getpid(), ProcessFileReading.read(getpid(), only: [PROX_FDTYPE_SOCKET])?.files ?? [])
        XCTAssertEqual(files.first { $0.socket.local?.port == port(near) }?.socket.remote?.port, port(listener))
        XCTAssertTrue(files.contains { $0.socket.local?.port == port(listener) && $0.socket.tcp == .listen })
        guard let framework = NetStatistics.live else { throw XCTSkip("this macOS has no such framework") }
        let all = try XCTUnwrap(framework.read(seconds: 60)).filter { $0.pid == getpid() }
        if all.isEmpty { throw XCTSkip("this macOS tells nothing here") }
        let mine = try XCTUnwrap(all.first { $0.socket.local?.port == port(listener) && $0.socket.remote?.port == port(near) })
        XCTAssertEqual(mine.received, 1_000)
        XCTAssertEqual(mine.socket.tcp, .established)
        XCTAssertEqual(all.first { $0.socket.local?.port == port(near) && $0.socket.remote != nil }?.sent, 1_000)
    }
}
