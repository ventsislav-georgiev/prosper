import Foundation
import Network
import os.log
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperWebBlock

/// #3516: a page's connection over real sockets of 127.0.0.1: a device's raw connection, DchConnection on a listener, and a server of the row.
/// The blocking calls are off main.
final class DchWebCarryTests: XCTestCase {
    private typealias S = DchWebSock
    private static let phone = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone", system: "iOS")

    /// A listener whose every connection is a DchConnection of that phone.
    private final class Mac: @unchecked Sendable {
        let port: UInt16
        private let listener: NWListener, queue = DispatchQueue(label: "test.web.mac"), live = DchWebShared<[DchConnection]>([])
        init(_ web: DchWeb) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [queue, live] c in
                let conn = DchConnection(conn: c, listener: .plain, queue: queue, log: Logger(subsystem: "test", category: "dch"), onClose: { _ in })
                conn.listSessions = { [] }
                conn.clipboard.enabled = { false }
                conn.commands.enabled = { false }
                conn.signIn = nil
                conn.node = DchWebCarryTests.phone
                conn.web = web
                live.change { $0.append(conn) }
                conn.start()
            }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 20) == .success, let p = listener.port?.rawValue else { throw CocoaError(.featureUnsupported) }
            port = p
        }
        /// What the system holds for the first device and it has not taken.
        var unsent: Int { queue.sync { live.value.first?.unsent() ?? -1 } }
        func stop() {
            listener.cancel()
            queue.sync { live.value.forEach { $0.close() } }
        }
    }

    private func mac(_ url: String, _ carries: DchWebCarries) throws -> Mac {
        let page = WebDevicePage(url: try XCTUnwrap(URL(string: url)), address: url)
        var web = DchWeb()
        web.isOn = { true }
        web.folder = { "/tmp/dch-test" }
        web.blocks = { _ in [DchWeb.Block(id: "w-1", page: page)] }
        web.carries = { carries }
        web.note = { _ in }
        let mac = try Mac(web)
        addTeardownBlock { mac.stop() }
        return mac
    }
    /// The connection of a device that carries, and the server's end of it.
    private func carried(_ mac: Mac, _ server: S, _ port: UInt16) throws -> (device: S, server: S) {
        let device = try S.dialled(mac.port)
        XCTAssertTrue(device.sends(DchWebLine.carry("w-1", Int(port))))
        let reply = try XCTUnwrap(device.frame())
        XCTAssertEqual(reply.type, DchFrame.ok, String(decoding: reply.payload, as: UTF8.self))
        return (device, try server.accepted())
    }
    /// What came in 0x10, and how it ended: with a 0x3a, or without.
    private static func body(_ device: S) -> (data: Data, isEnded: Bool) {
        var all = Data()
        while let frame = device.frame() {
            if frame.type == DchFrame.webEnd { return (all, true) }
            XCTAssertEqual(frame.type, DchFrame.data)
            XCTAssertLessThanOrEqual(frame.payload.count, 65536)
            all.append(frame.payload)
        }
        return (all, false)
    }
    private static func noise(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 9) }) }

    /// A POST, its answer, and each side's end: every byte, both ways at once.
    func testAPostAndItsAnswerPassWhole() async throws {
        let carries = await DchWebCarries(), (listener, port) = try S.listening(), mac = try mac("http://127.0.0.1:\(port)/", carries)
        let (device, server) = try carried(mac, listener, port), up = Self.noise(1_500_000), down = Self.noise(2_500_001)
        async let sent: Void = Task.detached {
            var rest = up
            while !rest.isEmpty {
                device.sends(DchFrame.encode(DchFrame.data, [UInt8](rest.prefix(65536))))
                rest = rest.dropFirst(65536)
            }
            device.sends(DchWebLine.end)
        }.value
        async let served = Task.detached { () -> (data: Data, end: S.End?) in
            let got = server.reads(up.count + 1)   // one more: only the end stops it
            server.sends(down)
            server.ends()
            return got
        }.value
        let back = await Task.detached { Self.body(device) }.value, got = await served
        await sent
        XCTAssertTrue(got.data == up && got.end == .end, "\(got.data.count) \(String(describing: got.end))")
        XCTAssertTrue(back.data == down && back.isEnded, "\(back.data.count) \(back.isEnded)")
        XCTAssertEqual(device.reads(1).end, .end, "both ended: the connection closes")
    }

    func testAResetGoesThroughEitherWay() async throws {
        let carries = await DchWebCarries(), (listener, port) = try S.listening(), mac = try mac("http://127.0.0.1:\(port)/", carries)
        do {
            var (device, server): (S, S?) = try carried(mac, listener, port)
            server?.sends(Data("half".utf8))
            XCTAssertEqual(device.frame()?.payload, Data("half".utf8))
            server?.resets()
            server = nil
            let rest = Self.body(device)
            XCTAssertEqual(rest.data.count, 0)
            XCTAssertFalse(rest.isEnded, "no end is told")
            _ = device
        }
        var (device, server): (S?, S) = try carried(mac, listener, port)
        device?.sends(DchWebLine.data("half"))
        XCTAssertEqual(server.reads(4).data, Data("half".utf8))
        device = nil   // closed without an end
        XCTAssertEqual(server.reads(1).end, .reset)
        for _ in 0..<1000 where await carries.number != 0 { try await Task.sleep(for: .milliseconds(10)) }
        let left = await carries.number
        XCTAssertEqual(left, 0)
    }

    /// Condition 10 and trial 6 of the design: what is under way at most while the other side reads nothing.
    func testNothingPilesUp() async throws {
        let carries = await DchWebCarries(), (listener, port) = try S.listening(), mac = try mac("http://127.0.0.1:\(port)/", carries)
        let (device, server) = try carried(mac, listener, port)
        let down = server.fills(), unsent = mac.unsent
        print("trial 6: \(down) bytes towards the device, \(unsent) of them in the link's buffer")
        // The last look let one piece more in. 0: the system says nothing about the buffer, and the port would be read without an end.
        XCTAssertGreaterThan(unsent, DchWebCarry.mostUnsent)
        XCTAssertLessThanOrEqual(unsent, DchWebCarry.mostUnsent + DchWebCarry.piece + 5)
        // With what the two sockets of the row hold: 0.9 MB was seen.
        XCTAssertLessThan(down, 2 << 20, "towards a device that reads nothing")
        let (other, quiet) = try carried(mac, listener, port)
        // One frame after the other; the header of each is 5 bytes.
        let frame = DchFrame.encode(DchFrame.data, [UInt8](repeating: 7, count: 65536)), up = other.fills(of: frame)
        XCTAssertGreaterThan(up, DchWebCarry.piece)
        print("trial 6: \(up) bytes towards the server")
        // Most of it is in the link's receive buffer, which is the system's own: 1.2 MB was seen, and it can be 4 MiB.
        XCTAssertLessThan(up, 5 << 20, "towards a server that reads nothing")
        // And it all comes as soon as somebody reads.
        let got = await Task.detached { () -> Int in
            var got = 0
            while got < down, let frame = device.frame() { got += frame.payload.count }
            return got
        }.value
        XCTAssertEqual(got, down)
        _ = quiet
    }

    /// localhost where only 127.0.0.1 listens, and a port where nobody does.
    func testTheRealDial() async throws {
        let carries = await DchWebCarries(), (listener, port) = try S.listening(), both = try mac("http://localhost:\(port)/", carries)
        let (device, server) = try carried(both, listener, port)
        server.sends(Data("hi".utf8))
        XCTAssertEqual(device.frame()?.payload, Data("hi".utf8))

        var closed: (sock: S, port: UInt16)? = try S.listening()
        let nobody = try XCTUnwrap(closed?.port)
        closed = nil
        let mac = try mac("http://127.0.0.1:\(nobody)/", carries), asks = try S.dialled(mac.port)
        asks.sends(DchWebLine.carry("w-1", Int(nobody)))
        let reply = try XCTUnwrap(asks.frame())
        XCTAssertEqual(DchWebLine.json(Data(count: 5) + reply.payload)["code"] as? String, "no_answer")
        XCTAssertEqual(asks.reads(1).end, .end)
    }

    /// Two requests in a row on a connection of its own each, a list first: what WKWebView's proxy will do.
    func testAListThenACarryOnOneConnection() async throws {
        let carries = await DchWebCarries(), (listener, port) = try S.listening(), mac = try mac("http://127.0.0.1:\(port)/", carries)
        let device = try S.dialled(mac.port)
        device.sends(DchWebLine.web(["do": "list", "session": "api"]))
        XCTAssertEqual(device.frame()?.type, DchFrame.ok)
        device.sends(DchWebLine.carry("w-1", Int(port)) + DchWebLine.data("GET"))
        XCTAssertEqual(device.frame()?.type, DchFrame.ok)
        XCTAssertEqual(try listener.accepted().reads(3).data, Data("GET".utf8))
    }

    /// This process's own sockets that lead to that port, connected or not.
    private static func files(to port: UInt16) -> Set<Int32> {
        let stride = MemoryLayout<proc_fdinfo>.stride, size = Int32(MemoryLayout<socket_fdinfo>.size)
        var all = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(max(0, proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0))) / stride + 64)
        let got = all.withUnsafeMutableBytes { proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return Set(all.prefix(max(0, Int(got)) / stride).filter { file in
            var info = socket_fdinfo()
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET), proc_pidfdinfo(getpid(), file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
            return UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_fport)) == port
        }.map(\.proc_fd))
    }

    /// Connects until one gets no answer: how many fit into the queue of a server is not the same on every macOS. On the one of CI
    /// (27.0.1) every one of 64 got some answer, so there is no silent server there and nothing to cut.
    private static func filled(_ port: UInt16) throws -> [DchWebSock] {
        var all: [DchWebSock] = []
        while all.count < 64 {
            let one = DchWebSock(Darwin.socket(AF_INET, SOCK_STREAM, 0))
            all.append(one)
            _ = fcntl(one.fd, F_SETFL, O_NONBLOCK)
            var address = S.loopback(port)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(one.fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if result == 0 { continue }
            guard errno == EINPROGRESS else { throw XCTSkip("no server is silent here: connect says \(errno)") }
            var wait = pollfd(fd: one.fd, events: Int16(POLLOUT), revents: 0)
            if poll(&wait, 1, 1_000) == 0 { return all }
        }
        throw XCTSkip("no server is silent here: \(all.count) connections all got an answer")
    }

    /// #3533: a server whose queue is full answers nothing for many seconds; the cut closes the file at once.
    func testADialThatIsCutClosesItsFile() async throws {
        let (listener, port) = try S.listening(waiting: 1), full = try Self.filled(port), queue = DispatchQueue(label: "test.web.dial")
        let answers = DchWebShared(0), before = Self.files(to: port)
        XCTAssertEqual(before, Set(full.map(\.fd)), "those that fill the queue")
        let cut = DchWebSocket.connect("127.0.0.1", port, on: queue) { _ in answers.change { $0 += 1 } }
        queue.sync {}
        XCTAssertEqual(Self.files(to: port).subtracting(before).count, 1, "under way")
        XCTAssertEqual(answers.value, 0)
        cut()
        cut()
        let end = ContinuousClock.now + .seconds(30)
        while Self.files(to: port) != before, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(Self.files(to: port), before, "its file is closed")
        queue.sync {}
        XCTAssertEqual(answers.value, 0, "a dial that is cut answers nothing")
        withExtendedLifetime((listener, full)) {}
    }

    /// The way to end a dial is none to end a connection.
    func testACutAfterTheAnswerDoesNothing() async throws {
        let (listener, port) = try S.listening(), queue = DispatchQueue(label: "test.web.dial"), got = DchWebShared<(any DchWebPort)?>(nil)
        let answered = expectation(description: "answered")
        let cut = DchWebSocket.connect("127.0.0.1", port, on: queue) { port in
            got.change { $0 = port }
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 30)
        let server = try listener.accepted(), dialled = try XCTUnwrap(got.value)
        cut()
        for _ in 0..<3 { queue.sync {} }
        queue.async { dialled.write(Data("hi".utf8)) { _ in } }
        XCTAssertEqual(server.reads(2).data, Data("hi".utf8))
        dialled.cut()
    }
}
