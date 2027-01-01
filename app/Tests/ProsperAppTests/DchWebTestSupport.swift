import Foundation
import Network
import os.log
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperWebBlock

/// A value many threads touch.
final class DchWebShared<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: T
    init(_ value: T) { kept = value }
    var value: T { lock.withLock { kept } }
    @discardableResult func change<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&kept) } }
}

/// A clock that only the row moves.
final class DchWebClock: @unchecked Sendable {
    private struct State { var now: TimeInterval = 1000, waits: [(at: TimeInterval, body: @Sendable () -> Void)] = [] }
    private let state = DchWebShared(State())
    var time: DchWebTime {
        DchWebTime(now: { [state] in state.value.now },
                   after: { [state] wait, body in state.change { $0.waits.append(($0.now + wait, body)) } })
    }
    var waiting: Int { state.value.waits.count }
    /// What comes due runs; what that sets anew, only when its time is over too.
    func pass(_ seconds: TimeInterval) {
        let due = state.change { s -> [@Sendable () -> Void] in
            s.now += seconds
            let due = s.waits.filter { $0.at <= s.now }
            s.waits.removeAll { $0.at <= s.now }
            return due.map(\.body)
        }
        due.forEach { $0() }
    }
}

/// A page's port that does what the row says.
final class DchWebFakePort: DchWebPort, @unchecked Sendable {
    struct State {
        var asked = 0, read: (@Sendable (DchWebRead) -> Void)?, written: [Data] = [], taken: (@Sendable (Bool) -> Void)?
        var takes = true, finished = 0, closed = 0, cuts = 0
    }
    let state = DchWebShared(State())
    var now: State { state.value }

    func read(_ most: Int, _ done: @escaping @Sendable (DchWebRead) -> Void) { state.change { $0.asked += 1; $0.read = done } }
    func write(_ data: Data, _ done: @escaping @Sendable (Bool) -> Void) {
        let takes = state.change { s -> Bool in
            s.written.append(data)
            if !s.takes { s.taken = done }
            return s.takes
        }
        if takes { done(true) }
    }
    func finish() { state.change { $0.finished += 1 } }
    func close() { state.change { $0.closed += 1 } }
    func cut() { state.change { $0.cuts += 1 } }

    /// The server sends, ends or resets.
    func gives(_ read: DchWebRead) {
        let done = state.change { s in defer { s.read = nil }; return s.read }
        done?(read)
    }
    /// The server takes the piece that waits.
    func takesOne(_ isTaken: Bool = true) {
        let done = state.change { s in defer { s.taken = nil }; return s.taken }
        done?(isTaken)
    }
}

/// One connection of a device, without a socket, and what it was sent.
final class DchWebLine: @unchecked Sendable {
    let conn: DchConnection, queue = DispatchQueue(label: "test.web")
    private struct State { var frames: [Data] = [], closes = 0, sends: [@Sendable (Bool) -> Void] = [], holds = false }
    private let state = DchWebShared(State())
    var frames: [Data] { state.value.frames }
    var types: [UInt8] { frames.compactMap(\.first) }
    var closes: Int { state.value.closes }
    var waitingSends: Int { state.value.sends.count }

    /// `holds`: nothing it is sent is taken before `takesAll`.
    init(_ node: TailscaleNode?, _ web: DchWeb?, on listener: DchListenerKind = .plain, holds: Bool = false) {
        let state = state
        state.change { $0.holds = holds }
        conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: listener, queue: queue,
                             log: Logger(subsystem: "test", category: "dch"), onClose: { _ in state.change { $0.closes += 1 } })
        conn.sendOverride = { frame in state.change { $0.frames.append(frame) } }
        conn.streamSendOverride = { frame, done in
            let waits = state.change { s -> Bool in
                s.frames.append(frame)
                if s.holds { s.sends.append(done) }
                return s.holds
            }
            if !waits { done(false) }
        }
        conn.listSessions = { [] }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        conn.signIn = nil
        conn.node = node
        conn.web = web
    }
    func takes(_ bytes: Data) { queue.sync { conn.ingest(bytes) } }
    func takesAll() {
        let sends = state.change { s in defer { s.sends = [] }; return s.sends }
        sends.forEach { $0(false) }
    }
    func cut() { queue.sync { conn.close() } }
    /// What was on its way to the queue has been done.
    func settles() { for _ in 0..<4 { queue.sync {} } }

    static func json(_ frame: Data?) -> [String: Any] {
        (frame.flatMap { try? JSONSerialization.jsonObject(with: $0.dropFirst(5)) }) as? [String: Any] ?? [:]
    }
    var code: String { Self.json(frames.last)["code"] as? String ?? "none" }
    static func web(_ fields: [String: Any]) -> Data { DchFrame.encode(DchFrame.web, json: ["v": 1].merging(fields) { $1 }) }
    static func carry(_ block: String = "w-1", _ port: Int = 49321, session: String = "api") -> Data {
        web(["do": "carry", "session": session, "block": block, "port": port])
    }
    static func data(_ text: String) -> Data { DchFrame.encode(DchFrame.data, Array(text.utf8)) }
    static func data(count: Int) -> Data { DchFrame.encode(DchFrame.data, [UInt8](repeating: 7, count: count)) }
    static let end = DchFrame.encode(DchFrame.webEnd, [])
}

/// A plain socket of a row, blocking, with a time after which a call gives up. Small buffers, so little hides in them.
final class DchWebSock: @unchecked Sendable {
    let fd: Int32
    init(_ fd: Int32, patience: Int = 20, buffer: Int32 = 16 << 10) {
        self.fd = fd
        var on: Int32 = 1, time = timeval(tv_sec: patience, tv_usec: 0), buffer = buffer
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, 4)
    }
    deinit { Darwin.close(fd) }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        (a.sin_len, a.sin_family, a.sin_port) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET), port.bigEndian)
        a.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        return a
    }
    /// A server on a port the system picks. `waiting`: so many connections nobody has accepted; the next one hangs.
    static func listening(waiting: Int32 = 16) throws -> (sock: DchWebSock, port: UInt16) {
        let s = DchWebSock(Darwin.socket(AF_INET, SOCK_STREAM, 0))
        var a = loopback(0), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s.fd, $0, size) == 0 && listen(s.fd, waiting) == 0 && getsockname(s.fd, $0, &size) == 0 }
        }
        guard ok else { throw CocoaError(.featureUnsupported) }
        return (s, UInt16(bigEndian: a.sin_port))
    }
    static func dialled(_ port: UInt16) throws -> DchWebSock {
        let s = DchWebSock(Darwin.socket(AF_INET, SOCK_STREAM, 0))
        var a = loopback(port)
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s.fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok else { throw CocoaError(.featureUnsupported) }
        return s
    }
    func accepted() throws -> DchWebSock {
        let got = accept(fd, nil, nil)
        guard got >= 0 else { throw CocoaError(.featureUnsupported) }
        return DchWebSock(got)
    }
    @discardableResult func sends(_ data: Data) -> Bool {
        var rest = data
        while !rest.isEmpty {
            let n = rest.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return false }
            rest = rest.dropFirst(n)
        }
        return true
    }
    enum End { case end, reset, late }
    /// Exactly `count` bytes, or what came before the end and how it ended.
    func reads(_ count: Int) -> (data: Data, end: End?) {
        var all = Data(), chunk = [UInt8](repeating: 0, count: 1 << 16)
        while all.count < count {
            let n = recv(fd, &chunk, min(chunk.count, count - all.count), 0), why = errno
            if n == 0 { return (all, .end) }
            if n < 0 { return (all, why == EAGAIN ? .late : .reset) }
            all.append(contentsOf: chunk[..<n])
        }
        return (all, nil)
    }
    func frame() -> (type: UInt8, payload: Data)? {
        let head = reads(5).data
        guard head.count == 5 else { return nil }
        return (head[0], reads(head.dropFirst().reduce(0) { $0 << 8 | Int($1) }).data)
    }
    /// How many bytes it can send before nobody takes any more for a second, twice in a row.
    func fills(of data: Data = Data(repeating: 7, count: 4096)) -> Int {
        var time = timeval(tv_sec: 1, tv_usec: 0), sent = 0, misses = 0
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        let chunk = [UInt8](data)
        while misses < 2, sent < 64 << 20 {
            let from = sent % chunk.count
            let n = chunk.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + from, chunk.count - from, 0) }
            if n > 0 { (sent, misses) = (sent + n, 0) } else if errno == EAGAIN { misses += 1 } else { return -1 }
        }
        return sent
    }
    func ends() { shutdown(fd, SHUT_WR) }
    /// The next close of it is a reset.
    func resets() {
        var now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
    }
}
