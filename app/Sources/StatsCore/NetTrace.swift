// #3179: the way to one address: four pings per hop, hops 1 to 20, until the target answers.
//
// Each ping leaves with a hop limit; the router at which it runs out answers "time exceeded". What the socket is relied on for is
// at the top of NetPing.swift.
//
// Each hop has a socket of its own, whose limit is set once, before its first ping. With one socket for all, macOS (seen on 27.2,
// IPv4 and IPv6) puts the limit that was set last on every ping still on its way out: four hops at once were all answered by the
// router of the fourth, though each setsockopt had worked. The hop sockets only send; one more socket hears the answers to all.
//
// What goes wrong ends the trace as failed with a sentence instead of a table of stars:
// - the system gives no socket (`noSocket`);
// - the hop limit is refused, or reads back as another number (`noHopLimit`);
// - the first round is over and no router was heard at any hop, though the way is longer than one (`noRouterHeard`). A network
//   that hides every router looks the same from here, so the sentence names both.

import Darwin
import Foundation

public enum NetTraceTime: Equatable, Sendable {
    case waiting
    case answered(ms: Double)
    /// None within the second.
    case none
    case unreachable(NetUnreachable)
}

public struct NetTraceHop: Equatable, Sendable {
    /// 1 for the first router.
    public let number: Int
    /// Four; in continuous rounds the newest takes the place of the oldest.
    public internal(set) var times = [NetTraceTime](repeating: .waiting, count: NetTrace.pingsPerHop)
    /// Who answered, in the order seen.
    public internal(set) var addresses: [NetAddress] = []
    /// Only when asked for, and only those that have one.
    public internal(set) var names: [NetAddress: String] = [:]
    public internal(set) var isTarget = false
}

public enum NetTraceState: Equatable, Sendable {
    case tracing, complete, stoppedAtLimit, failed(NetProbeError), continuous
}

public struct NetTraceUpdate: Equatable, Sendable {
    public let state: NetTraceState
    public let hops: [NetTraceHop]
}

/// `start`, `stop` and the two switches belong to one thread, the main one: after `stop` there no update comes any more.
public final class NetTrace: @unchecked Sendable {
    /// Asks `isWanted` when it is its turn, and then the system; nil = no name.
    typealias Reverse = @Sendable (NetAddress, _ isWanted: @escaping @Sendable () -> Bool, @escaping @Sendable (String?) -> Void) -> Void

    public static let pingsPerHop = 4, hopLimit = 20, mostUnderWay = 16
    /// The time for an answer, and the pause between continuous rounds.
    static let second = 1.0

    private struct Probe { let hop: Int, slot: Int }
    private struct Pending { let probe: Probe, sentAt: Double }

    private let clock: NetClock, open: NetEchoOpener, reverse: Reverse, out: NetHandOver<NetTraceUpdate>
    private let id: UInt16
    private let lock = NSLock()
    private var current: Int?
    private var target: NetAddress?
    /// The one that hears, and by hop number those that only send. All are open until `rest`.
    private var listener: (any NetEchoSocket)?, senders: [Int: any NetEchoSocket] = [:]
    private var timer: NetClock.Cancel?
    private var state = NetTraceState.tracing
    /// How the first round ended: what "continuously" goes back to.
    private var ended = NetTraceState.tracing
    private var hops: [NetTraceHop] = []
    private var todo: ArraySlice<Probe> = []
    private var pending: [UInt16: Pending] = [:]
    private var seq: UInt16 = 0, round = 0
    private var targetHop: Int?, heard = false
    private var blocked: (hop: Int, error: NetProbeError)?
    private var wantsContinuous = false, wantsNames = false
    private var asked: Set<NetAddress> = [], named: [NetAddress: String] = [:]

    public convenience init() { self.init(clock: .live()) }

    init(clock: NetClock, open: @escaping NetEchoOpener = NetLiveEchoSocket.open, reverse: @escaping Reverse = NetTrace.liveReverse,
         id: UInt16 = .random(in: 1 ... .max), firstSeq: UInt16 = 0, deliver: @escaping NetDeliver = netDeliverOnMain) {
        self.clock = clock; self.open = open; self.reverse = reverse; self.id = id; seq = firstSeq; out = NetHandOver(deliver)
    }

    deinit { stop() }

    /// Starts anew, with an empty table, also when a trace is under way. The two switches keep their places.
    public func start(_ target: NetAddress, onUpdate: @escaping @Sendable (NetTraceUpdate) -> Void) {
        stop()
        let r = out.begin(onUpdate)
        lock.withLock {
            current = r
            self.target = target
            state = .tracing; ended = .tracing
            hops = []; round = 0; targetHop = nil; heard = false; blocked = nil; asked = []; named = [:]
            todo = (1...Self.hopLimit).flatMap { hop in (0..<Self.pingsPerHop).map { Probe(hop: hop, slot: $0) } }[...]
            timer = clock.after(0) { [weak self] in self?.begin(r) }
        }
    }

    public func stop() {
        out.end()
        lock.withLock {
            current = nil
            rest()
        }
    }

    /// Every hop again and again once the first round is over, with a second between rounds. Off goes back to how that round ended.
    public func setContinuous(_ on: Bool) {
        lock.withLock {
            guard wantsContinuous != on else { return }
            wantsContinuous = on
            guard let r = current else { return }
            switch state {
            case .tracing, .failed: return
            case .complete, .stoppedAtLimit:
                timer?(); timer = nil
                if on { timer = clock.after(0) { [weak self] in self?.resume(r) } }
            case .continuous:
                rest()
                state = ended
                post(r)
            }
        }
    }

    /// Looks up the names of the hops, each address once a trace, as long as this is on.
    public func setNames(_ on: Bool) {
        lock.withLock {
            wantsNames = on
            guard on, let r = current else { return }
            hops.flatMap(\.addresses).forEach { askName($0, r) }
        }
    }

    // Everything below runs under the lock, except where a function takes it.

    /// Nothing under way, nothing open, no timer.
    private func rest() {
        timer?(); timer = nil
        listener?.close(); listener = nil
        senders.values.forEach { $0.close() }; senders = [:]
        pending = [:]; todo = []
    }

    private func begin(_ r: Int) {
        lock.withLock {
            guard current == r, listen(r) else { return }
            defer { if state == .tracing { post(r) } }
            pump(r)
        }
    }

    private func resume(_ r: Int) {
        lock.withLock {
            // A cancelled timer that waited for the lock still comes: switched off again, or a second one.
            guard current == r, wantsContinuous, state == .complete || state == .stoppedAtLimit else { return }
            timer = nil
            guard listen(r) else { return }
            state = .continuous
            nextRound(r)
            if state == .continuous { post(r) }   // no socket for a hop: `fail` has said so
        }
    }

    private func listen(_ r: Int) -> Bool {
        guard let target else { return false }
        switch open(target.isV6, { [weak self] in self?.received($0, r) }) {
        case let .failure(e): fail(.noSocket(e.code), r); return false
        case let .success(s): listener = s; return true
        }
    }

    /// The socket of one hop, opened when the hop is first needed. nil: the trace has failed.
    private func sender(_ hop: Int, _ isV6: Bool, _ r: Int) -> (any NetEchoSocket)? {
        if let s = senders[hop] { return s }
        switch open(isV6, nil) {
        case let .failure(e): fail(.noSocket(e.code), r); return nil
        case let .success(s):
            guard s.setHopLimit(hop) else {
                s.close()
                fail(.noHopLimit, r)
                return nil
            }
            senders[hop] = s
            return s
        }
    }

    private func fail(_ why: NetProbeError, _ r: Int) {
        rest()
        state = .failed(why)
        post(r)
    }

    private func nextRound(_ r: Int) {
        todo = hops.map { Probe(hop: $0.number, slot: round % Self.pingsPerHop) }[...]
        round += 1
        pump(r)
    }

    /// Sends what may be under way, then waits for the oldest, or ends the round.
    private func pump(_ r: Int) {
        while pending.count < Self.mostUnderWay, let p = todo.popFirst() {
            guard send(p, r) else { return }
        }
        timer?(); timer = nil
        if let oldest = pending.values.map(\.sentAt).min() {
            timer = clock.after(max(0.001, oldest + Self.second - clock.now())) { [weak self] in self?.expire(r) }
        } else {
            roundEnded(r)
        }
    }

    private func send(_ p: Probe, _ r: Int) -> Bool {
        guard let target else { return false }
        if state == .tracing, hops.last?.number != p.hop { hops.append(NetTraceHop(number: p.hop)) }
        guard let socket = sender(p.hop, target.isV6, r) else { return false }
        let n = seq
        seq &+= 1
        let sentAt = clock.now(), code = socket.send(NetEcho.request(id, n, isV6: target.isV6), to: target)
        if code == 0 {
            pending[n] = Pending(probe: p, sentAt: sentAt)
        } else if state == .continuous || code == ENOBUFS || code == EAGAIN {
            set(p, .none)   // full for a moment, or the network is away for a while
        } else {
            fail(.unreachable(by: nil, .system(code)), r)
            return false
        }
        return true
    }

    private func set(_ p: Probe, _ time: NetTraceTime) {
        guard let i = hops.firstIndex(where: { $0.number == p.hop }) else { return }
        hops[i].times[p.slot] = time
    }

    private func expire(_ r: Int) {
        lock.withLock {
            // Cancelled too late, it can come when the trace has just ended.
            guard current == r, state == .tracing || state == .continuous else { return }
            timer = nil
            let now = clock.now()
            for (n, p) in pending where now - p.sentAt >= Self.second - 0.000_001 {
                pending[n] = nil
                set(p.probe, .none)
            }
            pump(r)
            if state == .tracing || state == .continuous { post(r) }
        }
    }

    private func received(_ d: NetDatagram, _ r: Int) {
        let now = clock.now()
        lock.withLock {
            guard current == r, let target, let message = NetEcho.parse(d.bytes, isV6: target.isV6) else { return }
            let n: UInt16, time: (Double) -> NetTraceTime
            var isTarget = false, isBlocked: NetUnreachable?
            switch message {
            case let .reply(id, seq, content):
                guard id == self.id, content == NetEcho.content(id, seq) else { return }
                n = seq; isTarget = true; time = { .answered(ms: $0) }
            case let .timeExceeded(id, seq, asked):
                guard id == self.id, asked.isSame(as: target) else { return }
                n = seq; time = { .answered(ms: $0) }
            case let .unreachable(why, id, seq, asked):
                guard id == self.id, asked.isSame(as: target) else { return }
                n = seq; isBlocked = why; time = { _ in .unreachable(why) }
            }
            guard let p = pending[n], now - p.sentAt < Self.second else { return }   // late: `expire` counts it as none
            pending[n] = nil
            let hop = p.probe.hop
            set(p.probe, time(max(0, now - p.sentAt) * 1000))
            if let i = hops.firstIndex(where: { $0.number == hop }) {
                if !hops[i].addresses.contains(d.from) { hops[i].addresses.append(d.from) }
                if isTarget { hops[i].isTarget = true }
            }
            if !isTarget { heard = true }
            if state == .tracing {
                if isTarget, hop < targetHop ?? .max {
                    targetHop = hop   // everything behind the target is the target again
                    hops.removeAll { $0.number > hop }
                    pending = pending.filter { $0.value.probe.hop <= hop }
                    todo = todo.filter { $0.hop <= hop }[...]
                } else if let isBlocked, hop < blocked?.hop ?? .max {
                    blocked = (hop, .unreachable(by: d.from, isBlocked))
                    todo = todo.filter { $0.hop <= hop }[...]   // those under way may still find the target
                }
            }
            if wantsNames { askName(d.from, r) }
            pump(r)
            if state == .tracing || state == .continuous { post(r) }
        }
    }

    private func roundEnded(_ r: Int) {
        if state == .continuous {
            timer = clock.after(Self.second) { [weak self] in self?.again(r) }
            return
        }
        guard heard || targetHop == 1 else { return fail(.noRouterHeard, r) }
        if targetHop == nil, let blocked {
            hops.removeAll { $0.number > blocked.hop }
            return fail(blocked.error, r)
        }
        ended = targetHop == nil ? .stoppedAtLimit : .complete
        if wantsContinuous {
            state = .continuous
            timer = clock.after(Self.second) { [weak self] in self?.again(r) }
        } else {
            rest()
            state = ended
        }
        post(r)
    }

    private func again(_ r: Int) {
        lock.withLock {
            guard current == r, state == .continuous else { return }
            nextRound(r)
        }
    }

    private func askName(_ a: NetAddress, _ r: Int) {
        guard asked.insert(a).inserted else { return }
        _ = clock.after(0) { [weak self, reverse] in
            guard self?.isWanted(a, r) == true else { return }
            reverse(a, { [weak self] in self?.isWanted(a, r) == true }) { [weak self] in self?.name(a, $0, r) }
        }
    }

    /// Asked right before the system is. Switched off meanwhile, the address may be asked again when the names are wanted once more.
    private func isWanted(_ a: NetAddress, _ r: Int) -> Bool {
        lock.withLock {
            guard current == r else { return false }
            if !wantsNames { asked.remove(a) }
            return wantsNames
        }
    }

    private func name(_ a: NetAddress, _ text: String?, _ r: Int) {
        guard let text = text.flatMap(NetText.cleanName) else { return }
        lock.withLock {
            guard current == r else { return }
            named[a] = text
            post(r)
        }
    }

    private func post(_ r: Int) {
        let all = hops.map { hop in
            var h = hop
            for a in h.addresses { h.names[a] = named[a] }
            return h
        }
        out.post(NetTraceUpdate(state: state, hops: all), r)
    }

    /// Not those of `NetLookup`: routers whose names hang would keep every address from being looked up.
    static let nameThreads: OperationQueue = {
        let q = OperationQueue()
        q.name = "net-names"; q.maxConcurrentOperationCount = 8; q.qualityOfService = .userInitiated
        return q
    }()

    @Sendable static func liveReverse(_ a: NetAddress, _ isWanted: @escaping @Sendable () -> Bool, _ done: @escaping @Sendable (String?) -> Void) {
        nameThreads.addOperation {
            guard isWanted() else { return }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let code = a.withSockaddr { getnameinfo($0, $1, &name, socklen_t(name.count), nil, 0, NI_NAMEREQD) }
            done(code == 0 ? String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil)
        }
    }
}
