// #3179: one ping a second to one address, until stopped.
//
// The ICMP socket is the one `NetPingReader` uses: SOCK_DGRAM, no root. It is shared with `NetTrace`. What we rely on:
// - icmp(4), "Non-privileged ICMP": such a socket sends echo requests, takes IP_TTL, and receives echo replies, "destination
//   unreachable" and "time exceeded messages for traceroute". The IPv4 header is in front of what is read.
// - icmp6(4): the IPv6 header is taken off, the kernel fills in the checksum.
// - "Time exceeded" does reach such a socket, for IPv4 and for IPv6: seen from real routers on macOS 27.2.
// - Every ICMP socket of this Mac gets a copy of the answers to all of them, so an answer counts only with our id, number and
//   target, and one socket can hear for others that only send.

import Darwin
import Foundation

// MARK: - The socket

struct NetDatagram: Sendable {
    let from: NetAddress
    let bytes: [UInt8]
}

protocol NetEchoSocket: AnyObject, Sendable {
    /// False when the system did not take it.
    func setHopLimit(_ hops: Int) -> Bool
    /// 0, or the system's error number.
    func send(_ packet: [UInt8], to: NetAddress) -> Int32
    /// Only the first call does something. Nothing is sent after it.
    func close()
}

struct NetSocketError: Error { let code: Int32 }

/// `received` nil: a socket that only sends.
typealias NetEchoOpener = @Sendable (_ isV6: Bool, _ received: (@Sendable (NetDatagram) -> Void)?) -> Result<any NetEchoSocket, NetSocketError>

final class NetLiveEchoSocket: NetEchoSocket, @unchecked Sendable {
    let fd: Int32
    private let isV6: Bool, source: (any DispatchSourceRead)?
    private let lock = NSLock()
    private var isClosed = false

    @Sendable static func open(_ isV6: Bool, _ received: (@Sendable (NetDatagram) -> Void)?) -> Result<any NetEchoSocket, NetSocketError> {
        let fd = socket(isV6 ? AF_INET6 : AF_INET, SOCK_DGRAM, isV6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
        guard fd >= 0 else { return .failure(NetSocketError(code: errno)) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1, fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            let code = errno
            Darwin.close(fd)
            return .failure(NetSocketError(code: code))
        }
        // The answers to other programs' pings land here too. One byte has room for none: nothing piles up that nobody reads.
        var room: Int32 = received == nil ? 1 : 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &room, socklen_t(MemoryLayout<Int32>.size))
        return .success(NetLiveEchoSocket(fd, isV6, received))
    }

    private init(_ fd: Int32, _ isV6: Bool, _ received: (@Sendable (NetDatagram) -> Void)?) {
        self.fd = fd; self.isV6 = isV6
        guard let received else { source = nil; return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "net-echo", qos: .userInitiated))
        self.source = source
        source.setEventHandler { Self.read(fd, received) }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
    }

    deinit { close() }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            if let source { source.cancel() } else { Darwin.close(fd) }   // with a source it is closed after the last read
        }
    }

    func setHopLimit(_ hops: Int) -> Bool {
        lock.withLock {
            guard !isClosed else { return false }
            let level = isV6 ? IPPROTO_IPV6 : IPPROTO_IP, name = isV6 ? IPV6_UNICAST_HOPS : IP_TTL
            var value = Int32(clamping: hops), got: Int32 = -1
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard setsockopt(fd, level, name, &value, size) == 0, getsockopt(fd, level, name, &got, &size) == 0 else { return false }
            return got == value
        }
    }

    func send(_ packet: [UInt8], to: NetAddress) -> Int32 {
        lock.withLock {
            guard !isClosed else { return EBADF }
            return to.withSockaddr { sa, size in
                sendto(fd, packet, packet.count, 0, sa, size) == packet.count ? 0 : errno
            }
        }
    }

    private static func read(_ fd: Int32, _ received: @Sendable (NetDatagram) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        for _ in 0..<64 {   // then the source calls again
            var from = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &size) }
            }
            guard n > 0 else { return }
            let address = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { NetAddress($0) }
            }
            if let address { received(NetDatagram(from: address, bytes: Array(buffer.prefix(n)))) }
        }
    }
}

// MARK: - The packets

public enum NetUnreachable: Equatable, Sendable {
    case network, host, port, forbidden, other(UInt8)
    /// This Mac could not send; the system's error number.
    case system(Int32)

    public var sentence: String {
        switch self {
        case .network: "There is no way to that network."
        case .host: "The computer cannot be reached."
        case .port: "The port cannot be reached."
        case .forbidden: "A filter forbids it."
        case let .other(code): "It cannot be reached (code \(code))."
        case let .system(code): "This Mac could not send: \(String(cString: strerror(code)))."
        }
    }
}

enum NetEcho {
    enum Message: Equatable {
        case reply(id: UInt16, seq: UInt16, content: [UInt8])
        /// Answers of a router, about a request of ours: whom that one was for.
        case timeExceeded(id: UInt16, seq: UInt16, target: NetAddress)
        case unreachable(NetUnreachable, id: UInt16, seq: UInt16, target: NetAddress)
    }

    /// 32 bytes that belong to this one request.
    static func content(_ id: UInt16, _ seq: UInt16) -> [UInt8] {
        let key = [UInt8(id >> 8), UInt8(id & 0xff), UInt8(seq >> 8), UInt8(seq & 0xff)]
        return (0..<NetPing.contentBytes).map { key[$0 % 4] ^ UInt8(truncatingIfNeeded: $0) }
    }

    static func request(_ id: UInt16, _ seq: UInt16, isV6: Bool) -> [UInt8] {
        var p: [UInt8] = [isV6 ? 128 : 8, 0, 0, 0, UInt8(id >> 8), UInt8(id & 0xff), UInt8(seq >> 8), UInt8(seq & 0xff)]
        p += content(id, seq)
        if !isV6 {
            let sum = NetPingReader.checksum(p)
            p[2] = UInt8(sum >> 8); p[3] = UInt8(sum & 0xff)
        }
        return p
    }

    /// nil for everything that is not an answer to an echo request.
    static func parse(_ b: [UInt8], isV6: Bool) -> Message? {
        var at = 0
        if !isV6, let first = b.first, first >> 4 == 4 { at = Int(first & 0x0f) * 4 }
        guard b.count >= at + 8 else { return nil }
        let type = b[at], code = b[at + 1]
        if type == (isV6 ? 129 : 0) {
            return .reply(id: word(b, at + 4), seq: word(b, at + 6), content: Array(b[(at + 8)...]))
        }
        guard type == (isV6 ? 1 : 3) || (type == (isV6 ? 3 : 11) && code == 0) else { return nil }
        // Behind the 8 bytes stands our own packet: its IP header and at least 8 bytes of ours.
        let ip = at + 8
        let inner: Int, target: NetAddress?
        if isV6 {
            guard b.count >= ip + 48, b[ip] >> 4 == 6, b[ip + 6] == UInt8(IPPROTO_ICMPV6) else { return nil }
            inner = ip + 40
            target = NetAddress(bytes: Array(b[(ip + 24)..<(ip + 40)]))
        } else {
            guard b.count >= ip + 28, b[ip] >> 4 == 4, b[ip + 9] == UInt8(IPPROTO_ICMP) else { return nil }
            let length = Int(b[ip] & 0x0f) * 4
            guard length >= 20, b.count >= ip + length + 8 else { return nil }
            inner = ip + length
            target = NetAddress(bytes: Array(b[(ip + 16)..<(ip + 20)]))
        }
        guard let target, b[inner] == (isV6 ? 128 : 8) else { return nil }
        let id = word(b, inner + 4), seq = word(b, inner + 6)
        guard type == (isV6 ? 1 : 3) else { return .timeExceeded(id: id, seq: seq, target: target) }
        return .unreachable(reason(code, isV6: isV6), id: id, seq: seq, target: target)
    }

    private static func word(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) << 8 | UInt16(b[at + 1]) }

    private static func reason(_ code: UInt8, isV6: Bool) -> NetUnreachable {
        switch (isV6, code) {
        case (false, 0), (false, 6), (false, 11), (true, 0): .network
        case (false, 1), (false, 7), (false, 12), (true, 3): .host
        case (false, 3), (true, 4): .port
        case (false, 9), (false, 10), (false, 13), (true, 1): .forbidden
        default: .other(code)
        }
    }
}

/// Why ping or traceroute cannot go on.
public enum NetProbeError: Error, Equatable, Sendable {
    /// The system gave no socket; its error number.
    case noSocket(Int32)
    /// The system does not let a hop limit be set.
    case noHopLimit
    /// Not one router was heard on the whole way.
    case noRouterHeard
    /// `by` nil: this Mac itself.
    case unreachable(by: NetAddress?, NetUnreachable)

    public var sentence: String {
        switch self {
        case let .noSocket(code): "macOS does not allow it: \(String(cString: strerror(code)))."
        case .noHopLimit: "Traceroute is not possible here: macOS does not let the number of hops be set."
        case .noRouterHeard: "Traceroute is not possible here: no router on the way could be heard. Either macOS or this network keeps their answers back."
        case let .unreachable(by, why): (by.map { "\($0.text) says: " } ?? "") + why.sentence
        }
    }
}

// MARK: - Ping

public enum NetPingOutcome: Equatable, Sendable {
    case answered(ms: Double)
    /// No answer within the second.
    case lost
    /// `by` nil: this Mac itself.
    case unreachable(by: NetAddress?, NetUnreachable)
    case otherAddress(NetAddress, ms: Double)
    case wrongContent(ms: Double)
}

/// Only right answers have a time; a lost ping has none and is in no average, minimum, maximum or deviation.
public struct NetPingStatistics: Equatable, Sendable {
    /// Pings with a known end; the one under way is not among them.
    public private(set) var sent = 0
    /// Lost or unreachable.
    public private(set) var lost = 0
    public private(set) var fromOtherAddress = 0
    public private(set) var withWrongContent = 0
    public private(set) var minimum: Double?
    public private(set) var maximum: Double?
    private var answered = 0, mean = 0.0, squares = 0.0

    public init() {}
    init(_ outcomes: some Sequence<NetPingOutcome>) { outcomes.forEach { add($0) } }

    /// 0 to 1.
    public var lostShare: Double { sent == 0 ? 0 : Double(lost) / Double(sent) }
    public var average: Double? { answered == 0 ? nil : mean }
    /// Standard deviation over all answers.
    public var deviation: Double? { answered == 0 ? nil : (squares / Double(answered)).squareRoot() }

    mutating func add(_ outcome: NetPingOutcome) {
        sent += 1
        switch outcome {
        case .lost, .unreachable: lost += 1
        case .otherAddress: fromOtherAddress += 1
        case .wrongContent: withWrongContent += 1
        case let .answered(ms):
            answered += 1
            let d = ms - mean
            mean += d / Double(answered)
            squares += d * (ms - mean)
            minimum = min(minimum ?? ms, ms)
            maximum = max(maximum ?? ms, ms)
        }
    }
}

public struct NetPingUpdate: Equatable, Sendable {
    /// 1 for the first ping of the run.
    public let number: Int
    public let outcome: NetPingOutcome
    /// Over the last `NetPing.keeps` pings.
    public let kept: NetPingStatistics
    /// Since `start`.
    public let whole: NetPingStatistics
}

/// `start` and `stop` belong to one thread, the main one: after `stop` there no event comes any more.
public final class NetPing: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case ping(NetPingUpdate)
        /// The end of this run; nothing is open any more.
        case failed(NetProbeError)
    }

    public static let contentBytes = 32
    /// Ten minutes.
    public static let keeps = 600
    /// The time for an answer, and the time from one ping to the next: a ping has its end before the next one leaves.
    static let second = 1.0

    private struct Pending { let seq: UInt16, number: Int, sentAt: Double }

    private let clock: NetClock, open: NetEchoOpener, out: NetHandOver<Event>
    private let id: UInt16
    private let lock = NSLock()
    private var current: Int?
    private var socket: (any NetEchoSocket)?
    private var timer: NetClock.Cancel?
    private var pending: Pending?
    /// Goes on over every start: the answer to a ping of the run before must not fit one of this run.
    private var seq: UInt16, number = 0
    private var history: [NetPingOutcome] = [], whole = NetPingStatistics()

    public convenience init() { self.init(clock: .live()) }

    init(clock: NetClock, open: @escaping NetEchoOpener = NetLiveEchoSocket.open, id: UInt16 = .random(in: 1 ... .max),
         firstSeq: UInt16 = 0, deliver: @escaping NetDeliver = netDeliverOnMain) {
        self.clock = clock; self.open = open; self.id = id; seq = firstSeq; out = NetHandOver(deliver)
    }

    deinit { stop() }

    /// Starts anew, with empty statistics, also when a run is under way.
    public func start(_ target: NetAddress, onEvent: @escaping @Sendable (Event) -> Void) {
        stop()
        let r = out.begin(onEvent)
        lock.withLock {
            current = r
            timer = clock.after(0) { [weak self] in self?.begin(target, r) }
        }
    }

    public func stop() {
        out.end()
        lock.withLock { shut() }
    }

    private func shut() {
        current = nil
        timer?(); timer = nil
        socket?.close(); socket = nil
        pending = nil
    }

    private func begin(_ target: NetAddress, _ r: Int) {
        lock.withLock {
            guard current == r else { return }
            history = []; whole = NetPingStatistics(); number = 0
            switch open(target.isV6, { [weak self] in self?.received($0, target, r) }) {
            case let .failure(e):
                shut()
                out.post(.failed(.noSocket(e.code)), r)
            case let .success(s):
                socket = s
                sendNext(target, r)
            }
        }
    }

    private func tick(_ target: NetAddress, _ r: Int) {
        lock.withLock {
            guard current == r else { return }
            if let p = pending { settle(p.number, .lost, r) }
            sendNext(target, r)
        }
    }

    private func sendNext(_ target: NetAddress, _ r: Int) {
        guard let socket else { return }
        number += 1
        let p = Pending(seq: seq, number: number, sentAt: clock.now())
        seq &+= 1
        timer = clock.after(Self.second) { [weak self] in self?.tick(target, r) }
        let code = socket.send(NetEcho.request(id, p.seq, isV6: target.isV6), to: target)
        if code == 0 { pending = p } else { settle(p.number, .unreachable(by: nil, .system(code)), r) }
    }

    private func received(_ d: NetDatagram, _ target: NetAddress, _ r: Int) {
        let now = clock.now()
        guard let message = NetEcho.parse(d.bytes, isV6: target.isV6) else { return }
        lock.withLock {
            guard current == r, let p = pending, now - p.sentAt < Self.second else { return }   // late: the tick counts it as lost
            let ms = max(0, now - p.sentAt) * 1000
            switch message {
            case let .reply(id, seq, content):
                guard id == self.id, seq == p.seq else { return }
                settle(p.number, !d.from.isSame(as: target) ? .otherAddress(d.from, ms: ms)
                    : content != NetEcho.content(id, seq) ? .wrongContent(ms: ms) : .answered(ms: ms), r)
            case let .unreachable(why, id, seq, asked):
                guard id == self.id, seq == p.seq, asked.isSame(as: target) else { return }
                settle(p.number, .unreachable(by: d.from, why), r)
            case .timeExceeded: return   // the way is longer than the system's hop limit, or a loop: no answer
            }
        }
    }

    private func settle(_ number: Int, _ outcome: NetPingOutcome, _ r: Int) {
        pending = nil
        whole.add(outcome)
        history.append(outcome)
        if history.count > Self.keeps { history.removeFirst(history.count - Self.keeps) }
        out.post(.ping(NetPingUpdate(number: number, outcome: outcome, kept: NetPingStatistics(history), whole: whole)), r)
    }
}
