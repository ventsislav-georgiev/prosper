import Darwin
import XCTest
@testable import ProcessHelperCore
@testable import ProcessHelperService
@testable import StatsCore

/// #3678: one connection is closed by a reset. Nothing is ever sent here: whoever sends is made up in every row, and no row opens a raw
/// socket. The one real connection is this test's own, on 127.0.0.1, and is only looked at.
final class HelperResetTests: XCTestCase {
    private static let ref = ProcessRef(pid: 77, uniqueID: 1_077, pidVersion: 3)
    private static func connection(_ next: UInt32 = 500, _ change: (inout Parts) -> Void = { _ in }) -> HelperConnection {
        var parts = Parts()
        change(&parts)
        return HelperConnection(id: parts.id, owner: parts.owner, delegate: parts.delegate, local: .init(address: parts.local, port: parts.port),
                                remote: .init(address: parts.remote, port: parts.remotePort), isEstablished: parts.isEstablished, next: next)
    }
    private struct Parts {
        var id: UInt64 = 5, owner: Int32 = 77, delegate: Int32 = 0, local: UInt32 = 0xC000_020A, port: UInt16 = 50_001, remote: UInt32 = 0xC000_0207, remotePort: UInt16 = 993, isEstablished = true
    }

    // MARK: the packet

    /// The bytes were made beside this, with Python's struct and the sums as a remainder of 65,535.
    func testThePacketByteByByte() {
        let packet = HelperReset.packet(from: .init(address: 0xC000_0207, port: 993), to: .init(address: 0xC000_020A, port: 50_001), sequence: 0xFEDC_BA98)
        XCTAssertEqual(packet, [
            0x45, 0x00, 0x00, 0x28, 0x00, 0x00, 0x00, 0x00, 0x01, 0x06, 0x35, 0xBF, 0xC0, 0x00, 0x02, 0x07, 0xC0, 0x00, 0x02, 0x0A,
            0x03, 0xE1, 0xC3, 0x51, 0xFE, 0xDC, 0xBA, 0x98, 0x00, 0x00, 0x00, 0x00, 0x50, 0x04, 0x00, 0x00, 0xAB, 0x26, 0x00, 0x00])
    }

    // MARK: closing

    /// What the kernel says, one answer after the other; the last one stays.
    private final class Mac {
        var answers: [HelperConnection.Look], sends: [Int32] = [], isOurs = true, program = ProcessRef.Look.found(HelperResetTests.ref)
        private(set) var did: [String] = [], packets: [[UInt8]] = []
        init(_ answers: [HelperConnection.Look]) { self.answers = answers }

        var outside: HelperReset.Outside {
            .init(find: { id in
                self.did.append("find \(id)")
                return self.answers.count > 1 ? self.answers.removeFirst() : self.answers.first ?? .none
            }, program: { self.did.append("program \($0)"); return self.program }, isOurs: { self.did.append("ours \($0 == 0xC000_020A)"); return self.isOurs },
                  send: { packet, to in
                self.did.append("send \(to == 0xC000_020A)")
                self.packets.append(packet)
                return self.sends.isEmpty ? 0 : self.sends.removeFirst()
            }, pause: { self.did.append("pause") })
        }
        func close() -> [Int32] {
            let (result, errno) = HelperReset.close(HelperResetTests.connection(), HelperResetTests.ref, outside)
            return [result.rawValue, errno]
        }
    }
    private func said(_ result: HelperResult, _ errno: Int32 = 0) -> [Int32] { [result.rawValue, errno] }

    func testItIsReadAgainRightBeforeAndCountsAsClosedWhenItIsGone() {
        let mac = Mac([.found(Self.connection(501)), .found(Self.connection(501)), .none])
        XCTAssertEqual(mac.close(), said(.done))
        XCTAssertEqual(mac.did, ["program 77", "ours true", "find 5", "send true", "pause", "find 5", "pause", "find 5"])
        XCTAssertEqual(mac.packets, [HelperReset.packet(from: .init(address: 0xC000_0207, port: 993), to: .init(address: 0xC000_020A, port: 50_001), sequence: 501)],
                       "from the other end to this Mac's, with the number of this moment")
    }

    func testTwoTriesAndNoThird() {
        let mac = Mac([.found(Self.connection(501))] + Array(repeating: .found(Self.connection(501)), count: HelperReset.looks) + [.found(Self.connection(900))])
        XCTAssertEqual(mac.close(), said(.stillThere))
        XCTAssertEqual(mac.packets.map { Array($0[24..<28]) }, [[0, 0, 1, 245], [0, 0, 3, 132]], "the second has the new number")
        XCTAssertEqual(mac.did.count { $0 == "pause" }, 2 * HelperReset.looks)

        let late = Mac(Array(repeating: .found(Self.connection()), count: HelperReset.looks + 1) + [.none])
        XCTAssertEqual(late.close(), said(.done), "it went between the last look and the second try")
        XCTAssertEqual(late.packets.count, 1)
    }

    /// Anything else than the connection the person was asked about: nothing is sent.
    func testWhatChangedIsNotClosed() {
        let changes: [(String, (inout Parts) -> Void)] = [
            ("another id", { $0.id = 6 }), ("another owner", { $0.owner = 78 }), ("another delegate", { $0.delegate = 79 }), ("another address here", { $0.local += 1 }), ("another port here", { $0.port += 1 }),
            ("another address there", { $0.remote += 1 }), ("another port there", { $0.remotePort += 1 }), ("closing", { $0.isEstablished = false })]
        for (what, change) in changes {
            let mac = Mac([.found(Self.connection(500, change))])
            XCTAssertEqual(mac.close(), said(.gone), what)
            XCTAssertEqual(mac.packets.count, 0, what)
        }
        for (answer, want) in [(HelperConnection.Look.none, said(.gone)), (.otherKind, said(.gone)), (.unreadable(EIO), said(.unreadable, EIO))] {
            let mac = Mac([answer])
            XCTAssertEqual(mac.close(), want)
            XCTAssertEqual(mac.packets.count, 0)
        }
        for program in [ProcessRef.Look.none, .unreadable, .found(ProcessRef(pid: 77, uniqueID: 1_077, pidVersion: 4))] {
            let mac = Mac([.found(Self.connection())])
            mac.program = program
            XCTAssertEqual(mac.close(), said(.gone), "\(program)")
            XCTAssertEqual(mac.packets.count, 0)
        }
        let away = Mac([.found(Self.connection())])
        away.isOurs = false
        XCTAssertEqual(away.close(), said(.gone), "the address is no longer this Mac's")
        XCTAssertEqual(away.packets.count, 0)
    }

    func testWhatGoesWrongWhileItIsSent() {
        for (errno, want) in [(EPERM, HelperResult.protectedByMacOS), (EHOSTUNREACH, .unreadable)] {
            let mac = Mac([.found(Self.connection())])
            mac.sends = [errno]
            XCTAssertEqual(mac.close(), said(want, errno))
            XCTAssertEqual(mac.packets.count, 1)
        }
        let second = Mac([.found(Self.connection())])
        second.sends = [0, EHOSTUNREACH]
        XCTAssertEqual(second.close(), said(.stillThere, EHOSTUNREACH))

        let blind = Mac([.found(Self.connection()), .unreadable(ENOMEM)])
        XCTAssertEqual(blind.close(), said(.timeout, ENOMEM), "sent, and nobody knows what came of it")
        XCTAssertEqual(blind.packets.count, 1)
        let once = Mac([.found(Self.connection()), .unreadable(ENOMEM), .none])
        XCTAssertEqual(once.close(), said(.done), "one look that failed is no end")
        let other = Mac([.found(Self.connection()), .found(Self.connection(1) { $0.isEstablished = false })])
        XCTAssertEqual(other.close(), said(.stillThere), "it is closing and not gone; no second packet")
        XCTAssertEqual(other.packets.count, 1)
    }

    // MARK: the kernel's list

    private func look(_ id: UInt64 = 5, _ change: (inout SocketBlock.Made) -> Void = { _ in }) -> HelperConnection.Look {
        HelperReset.look(id, in: [SocketBlock.made { $0.connection = 4 }.data, SocketBlock.made { $0.connection = 5; change(&$0) }.data])
    }

    func testWhereTheNumbersStand() {
        let want = HelperConnection(id: 5, owner: 77, delegate: 88, local: .init(address: 0xC000_020A, port: 50_001), remote: .init(address: 0xC633_6404, port: 443), next: 4_000_000_000)
        XCTAssertEqual(look { ($0.delegate, $0.answered, $0.next) = (88, 4_000_000_000, 4_000_000_100) }, .found(want), "the last number it answered, not the next one")
        XCTAssertEqual(look(6), .none)
        XCTAssertEqual(look { ($0.versions, $0.local, $0.remote) = (2, ("2001:db8::1", 1), ("2001:db8::2", 2)) }, .otherKind)
        XCTAssertEqual(look { $0.versions = 3 }, .otherKind)
        for state: UInt32 in 0...10 where state != 4 {
            guard case .found(let one) = look(5, { $0.state = state }) else { return XCTFail("\(state)") }
            XCTAssertFalse(one.isEstablished)
        }
    }

    func testAnotherListIsRefused() {
        let right = SocketBlock.made { $0.connection = 5 }, parts = right.parts
        func joined(_ change: (inout [[UInt8]]) -> Void) -> [Data] {
            var all = parts
            change(&all)
            return [Data(all.joined())]
        }
        func number(_ part: Int, _ at: Int, _ value: UInt32) -> [Data] { joined { SocketBlock.put(value, at, in: &$0[part]) } }
        XCTAssertNotEqual(HelperReset.look(5, in: [right.data]), .unreadable(EIO), "control")
        let wrong: [(String, [Data])] = [
            ("longer ends", number(0, 0, 112)), ("another one first", joined { $0.swapAt(0, 1) }), ("longer state", number(5, 0, 208)), ("shorter state", number(5, 0, 200)), ("past the end", number(5, 0, .max)), ("length 0", number(2, 0, 0)),
            ("unknown kind", number(3, 4, 64)), ("twice", joined { $0.append($0[1]) }), ("no owner", joined { $0.remove(at: 1) }), ("no state", joined { $0.removeLast() }), ("cut", [Data(right.data.dropLast(8))]), ("cut in a head", [Data(right.data.prefix(108))]),
            ("nothing", [Data()]), ("UDP", [SocketBlock.made { ($0.connection, $0.transport) = (5, 17) }.data]), ("no owner's number", [SocketBlock.made { ($0.connection, $0.pid) = (5, 0) }.data]),
            ("state 11", [SocketBlock.made { ($0.connection, $0.state) = (5, 11) }.data]), ("the same id twice", [right.data, right.data])]
        for (what, entries) in wrong { XCTAssertEqual(HelperReset.look(5, in: entries), .unreadable(EIO), what) }
        XCTAssertEqual(HelperReset.look(6, in: number(0, 0, 112)), .unreadable(EIO), "also when another one is looked for: it would count as closed")
    }

    /// The id is the same number in the kernel's list and in the open files of the program, and the number for the reset goes on with each
    /// byte that came in and was answered: 1,000 of them.
    func testARealPairInThisProcess() async throws {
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

        var ends = ProcessSocket(family: .ipv4, kind: .tcp, local: .init(host: "127.0.0.1", port: port(listener)), remote: .init(host: "127.0.0.1", port: port(near)))
        let id = try XCTUnwrap(ends.connectionID(of: getpid()))
        ends.remote?.port = 1
        XCTAssertTrue(ends.connectionID(of: getpid()) == nil)
        let first = HelperReset.find(id)
        if first == .none { throw XCTSkip("macOS gives a plain user none") }
        guard case .found(let before) = first else { return XCTFail("\(first)") }
        XCTAssertEqual([before.local.port, before.remote.port], [port(listener), port(near)])
        XCTAssertEqual([before.local.address, before.remote.address], [0x7F00_0001, 0x7F00_0001])
        XCTAssertEqual([before.owner, before.delegate], [getpid(), 0])
        XCTAssertTrue(before.isEstablished)

        var bytes = [UInt8](repeating: 1, count: 1_000), got = 0
        XCTAssertEqual(write(near, &bytes, 1_000), 1_000)
        while got < 1_000 { let n = read(far, &bytes, 1_000 - got); guard n > 0 else { return XCTFail("nothing came") }; got += n }
        var came: UInt32 = 0
        let end = ContinuousClock.now + .seconds(60)        // the answer may be held back for a moment
        while came != 1_000, ContinuousClock.now < end {
            if case .found(let now) = HelperReset.find(id) { came = now.next &- before.next }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(came, 1_000)
    }

    func testWhichAddressesAreOfThisMac() {
        XCTAssertTrue(HelperReset.isOurs(0x7F00_0001))
        for other: UInt32 in [0, 0xC000_0207, 0xFFFF_FFFF, 0xE000_0001] { XCTAssertFalse(HelperReset.isOurs(other), "\(other)") }
    }
}
