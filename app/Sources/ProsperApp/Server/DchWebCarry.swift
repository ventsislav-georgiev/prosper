import Darwin
import Foundation
import os

/// #3516: the clock of the carried connections; the rows give their own.
struct DchWebTime: Sendable {
    var now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { wait, body in
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait, execute: body)
    }
}

enum DchWebRead: Sendable {
    case bytes(Data)
    /// The server sends no more and may still read.
    case end
    case failed
}

/// The connection to a page's port. One read and one write at a time; after `close` or `cut` nothing is answered any more.
protocol DchWebPort: AnyObject, Sendable {
    /// At most `most` bytes, as soon as there are any.
    func read(_ most: Int, _ done: @escaping @Sendable (DchWebRead) -> Void)
    /// Answers when the port took all of it.
    func write(_ data: Data, _ done: @escaping @Sendable (_ isTaken: Bool) -> Void)
    /// Nothing more will be written; reading goes on.
    func finish()
    func close()
    /// As a reset, so the server never takes a cut request for a whole one.
    func cut()
}

/// #3516: one connection of a device's web view, carried to a page's port (docs/protocol/remote-frames.md, 0x39 carry). It reads and changes
/// no byte. Everything is on `queue`, the one of its DchConnection.
///
/// One piece each way: the port is read again only when the link took the last piece and not too much of it still waits in the system, and
/// the link only when the port took the last one (`isFull`). An end is told as an end (0x3a); everything else closes without one.
final class DchWebCarry: @unchecked Sendable {
    static let piece = 64 << 10
    /// A piece nobody takes for so long ends the connection. Silence alone never does.
    static let stuckAfter: TimeInterval = 60
    /// So much may wait in the system's buffer for the device before the port is read again. Network.framework has no size for that buffer.
    static let mostUnsent = 128 << 10

    /// The side of the device.
    struct Link: Sendable {
        var send: @Sendable (Data, @escaping @Sendable (_ failed: Bool) -> Void) -> Void
        /// With one last frame, or without a word.
        var close: @Sendable (_ last: Data?) -> Void
        /// Bytes the system has and the device has not taken yet.
        var unsent: @Sendable () -> Int
        /// `isFull` is over.
        var isFree: @Sendable () -> Void
    }

    private enum Phase { case checking, open, over }
    private enum Side { case link, port }

    let queue: DispatchQueue
    private let link: Link
    private let time: DchWebTime
    private var phase = Phase.checking
    private var port: (any DchWebPort)?
    /// The piece of the device the port has not taken.
    private var held: Data?
    private var isSending = false, linkEnded = false, portEnded = false
    /// Since when a side has not taken its piece, and the sides a timer is set for: one at most each.
    private var since: [Side: TimeInterval] = [:]
    private var armed: Set<Side> = []
    /// Told once at the end, whatever it was; at once when that is over already.
    private let end = OSAllocatedUnfairLock(initialState: (isOver: false, tell: [@Sendable () -> Void]()))

    init(queue: DispatchQueue, link: Link, time: DchWebTime) { (self.queue, self.link, self.time) = (queue, link, time) }

    /// From any thread.
    func whenOver(_ tell: @escaping @Sendable () -> Void) {
        if end.withLock({ if !$0.isOver { $0.tell.append(tell) }; return $0.isOver }) { tell() }
    }

    // MARK: from DchWeb, on main

    func begins(at port: any DchWebPort) {
        queue.async { [self] in
            guard phase == .checking else { return port.cut() }   // the device left meanwhile
            (phase, self.port) = (.open, port)
            send(DchFrame.encode(DchFrame.ok, json: ["v": DchWeb.version])) { $0.reads() }
            if held != nil { writes() } else if linkEnded { port.finish() }
        }
    }

    /// What was held goes nowhere.
    func refuse(_ why: DchWebRefused) {
        queue.async { [self] in if phase == .checking { ends(last: why.frame) } }
    }

    func cut() { queue.async { [self] in ends() } }

    // MARK: from the device, on `queue`

    /// The port has not taken the last piece: nothing more is read from the device. While the check runs the device is still read, and a
    /// second piece ends it.
    var isFull: Bool { phase == .open && held != nil }

    /// Judged on the header alone.
    static func takes(_ type: UInt8, _ length: Int) -> Bool { type == DchFrame.data ? length <= piece : type == DchFrame.webEnd && length == 0 }

    func takes(_ data: Data) {
        guard phase != .over, !data.isEmpty else { return }
        guard held == nil, !linkEnded else { return ends() }
        held = data
        if phase == .open { writes() }
    }

    func linkEnds() {
        guard phase != .over else { return }
        guard !linkEnded else { return ends() }
        linkEnded = true
        if phase == .open, held == nil { port?.finish() }
        endsWhenDone()
    }

    /// The link is closed, by whoever.
    func linkClosed() { ends() }

    // MARK: the two ways

    private func writes() {
        guard let held, let port else { return }
        waits(for: .port)
        port.write(held) { [weak self] isTaken in
            self?.queue.async { [weak self] in   // in a turn of its own: many small pieces would call each other
                guard let self, self.phase == .open else { return }
                guard isTaken else { return self.ends() }
                (self.held, self.since[.port]) = (nil, nil)
                if self.linkEnded { self.port?.finish() }
                self.endsWhenDone()
                if self.phase == .open { self.link.isFree() }
            }
        }
    }

    private func reads() {
        guard phase == .open, !portEnded else { return }
        port?.read(Self.piece) { [weak self] read in
            self?.queue.async { [weak self] in
                guard let self, self.phase == .open else { return }
                switch read {
                case .bytes(let data): self.send(DchFrame.encode(DchFrame.data, [UInt8](data))) { $0.readsWhenRoom() }
                case .end:
                    self.portEnded = true
                    self.send(DchFrame.encode(DchFrame.webEnd, [])) { $0.endsWhenDone() }
                case .failed: self.ends()
                }
            }
        }
    }

    /// The system tells nobody when its buffer empties, so this looks again, and only while it is too full.
    private func readsWhenRoom(waited: TimeInterval = 0, least: Int = .max) {
        guard phase == .open else { return }
        let unsent = link.unsent()
        guard unsent > Self.mostUnsent else { return reads() }
        let waited = unsent < least ? 0 : waited
        guard waited < Self.stuckAfter else { return ends() }
        let nap = min(0.25, max(0.01, waited))
        time.after(nap) { [weak self] in self?.queue.async { [weak self] in self?.readsWhenRoom(waited: waited + nap, least: min(least, unsent)) } }
    }

    private func send(_ frame: Data, then: @escaping @Sendable (DchWebCarry) -> Void) {
        isSending = true
        waits(for: .link)
        link.send(frame) { [weak self] failed in
            self?.queue.async { [weak self] in
                guard let self, self.phase == .open else { return }
                (self.isSending, self.since[.link]) = (false, nil)
                if failed { self.ends() } else { then(self) }
            }
        }
    }

    // MARK: the end

    private func waits(for side: Side) {
        since[side] = time.now()
        if armed.insert(side).inserted { wakes(for: side, in: Self.stuckAfter) }
    }

    private func wakes(for side: Side, in wait: TimeInterval) {
        time.after(wait) { [weak self] in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.armed.remove(side)
                guard self.phase == .open, let since = self.since[side] else { return }
                let left = since + Self.stuckAfter - self.time.now()
                if left <= 0 { return self.ends() }
                self.armed.insert(side)
                self.wakes(for: side, in: left)
            }
        }
    }

    private func endsWhenDone() {
        guard phase == .open, linkEnded, portEnded, held == nil, !isSending else { return }
        ends(isWhole: true)
    }

    private func ends(isWhole: Bool = false, last: Data? = nil) {
        guard phase != .over else { return }
        (phase, held, since) = (.over, nil, [:])
        if isWhole { port?.close() } else { port?.cut() }
        port = nil
        link.close(last)
        let tell = end.withLock { end in
            defer { end = (true, []) }
            return end.tell
        }
        tell.forEach { $0() }
    }
}

/// #3516: a TCP connection to a port of this Mac. A socket of our own, because Network.framework lets nobody choose the size of its buffers.
final class DchWebSocket: DchWebPort, @unchecked Sendable {
    /// Of each of the system's two buffers.
    static let buffer: Int32 = 64 << 10

    private enum Side { case read, write }
    /// Closed when the last source that looks at it is over.
    private final class File: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    private let file: File, queue: DispatchQueue
    private var sources: [Side: any DispatchSourceProtocol] = [:], then: [Side: @Sendable () -> Void] = [:]
    private var isOver = false

    private init(_ file: File, _ queue: DispatchQueue) { (self.file, self.queue) = (file, queue) }

    /// A dial that has not been answered. Only on the queue.
    private final class Dial: @unchecked Sendable { var socket: DchWebSocket? }

    /// `address`: 127.0.0.1 or ::1, never a name. Answers once, on `queue`; nil when nothing listens there.
    /// What it gives back ends the dial, from any thread: its file is closed and nothing is answered. After the answer it does nothing.
    static func connect(_ address: String, _ port: UInt16, on queue: DispatchQueue,
                        _ done: @escaping @Sendable ((any DchWebPort)?) -> Void) -> @Sendable () -> Void {
        let dial = Dial()
        queue.async {
            guard let socket = make(address, port, queue) else { return done(nil) }
            dial.socket = socket
            socket.waits(.write) {
                dial.socket = nil
                var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(socket.file.fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    socket.close()
                    return done(nil)
                }
                done(socket)
            }
        }
        return {
            queue.async {
                dial.socket?.cut()
                dial.socket = nil   // whoever keeps this closure keeps no file open
            }
        }
    }

    /// The dial is on its way; nil: it failed at once.
    private static func make(_ address: String, _ port: UInt16, _ queue: DispatchQueue) -> DchWebSocket? {
        var v4 = sockaddr_in(), v6 = sockaddr_in6()
        let is4 = inet_pton(AF_INET, address, &v4.sin_addr) == 1
        guard is4 || inet_pton(AF_INET6, address, &v6.sin6_addr) == 1 else { return nil }
        let fd = Darwin.socket(is4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let file = File(fd)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        func set(_ level: Int32, _ name: Int32, _ value: Int32) {
            var value = value
            setsockopt(fd, level, name, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        set(SOL_SOCKET, SO_NOSIGPIPE, 1)
        set(IPPROTO_TCP, TCP_NODELAY, 1)
        set(SOL_SOCKET, SO_SNDBUF, buffer)
        set(SOL_SOCKET, SO_RCVBUF, buffer)
        func dial<A>(_ address: inout A) -> Int32 {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<A>.size)) }
            }
        }
        let result: Int32
        if is4 {
            (v4.sin_len, v4.sin_family, v4.sin_port) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET), port.bigEndian)
            result = dial(&v4)
        } else {
            (v6.sin6_len, v6.sin6_family, v6.sin6_port) = (UInt8(MemoryLayout<sockaddr_in6>.size), sa_family_t(AF_INET6), port.bigEndian)
            result = dial(&v6)
        }
        guard result == 0 || errno == EINPROGRESS else { return nil }
        return DchWebSocket(file, queue)
    }

    // MARK: on `queue`

    /// It keeps itself alive until that happens or it is closed.
    private func waits(_ side: Side, _ body: @escaping @Sendable () -> Void) {
        guard !isOver else { return }
        let source: any DispatchSourceProtocol
        switch side {
        case .read: source = DispatchSource.makeReadSource(fileDescriptor: file.fd, queue: queue)
        case .write: source = DispatchSource.makeWriteSource(fileDescriptor: file.fd, queue: queue)
        }
        (sources[side], then[side]) = (source, body)
        source.setEventHandler { [weak self] in self?.comes(side) }
        source.setCancelHandler { [file] in _ = file }   // open until the source has let go of it
        source.resume()
    }

    private func comes(_ side: Side) {
        sources.removeValue(forKey: side)?.cancel()
        then.removeValue(forKey: side)?()
    }

    func read(_ most: Int, _ done: @escaping @Sendable (DchWebRead) -> Void) {
        guard !isOver else { return }
        var count = 0, failure: Int32 = 0
        let bytes = [UInt8](unsafeUninitializedCapacity: most) { room, filled in
            repeat { (count, failure) = (recv(file.fd, room.baseAddress, most, 0), errno) } while count < 0 && failure == EINTR
            filled = max(count, 0)
        }
        if count > 0 { return done(.bytes(Data(bytes))) }
        if count == 0 { return done(.end) }
        guard failure == EAGAIN else { return done(.failed) }
        waits(.read) { [self] in read(most, done) }
    }

    func write(_ data: Data, _ done: @escaping @Sendable (Bool) -> Void) {
        guard !isOver else { return }
        var rest = data
        while !rest.isEmpty {
            let (count, failure) = rest.withUnsafeBytes { (Darwin.send(file.fd, $0.baseAddress, $0.count, 0), errno) }
            if count >= 0 { rest = rest.dropFirst(count); continue }
            if failure == EINTR { continue }
            guard failure == EAGAIN else { return done(false) }
            let left = rest
            return waits(.write) { [self] in write(left, done) }
        }
        done(true)
    }

    func finish() { if !isOver { shutdown(file.fd, SHUT_WR) } }

    func close() {
        isOver = true
        sources.values.forEach { $0.cancel() }
        (sources, then) = ([:], [:])
    }

    /// From any thread: DchWeb cuts one it has dialled for nothing.
    func cut() {
        queue.async { [self] in
            guard !isOver else { return }
            var now = linger(l_onoff: 1, l_linger: 0)
            setsockopt(file.fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
            close()
        }
    }
}
