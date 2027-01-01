// #3374: the TCP and UDP connections of this person's programs, with their bytes. NetworkStatistics is a private framework of
// macOS: loaded when the first reading is asked for, each of its symbols looked up. One that is missing, no answer, or an empty
// one: the sockets among the open files, which have no bytes. Measured on macOS 27.3: without root it tells only of the
// person's own programs, 130 connections in 4 ms, with the bytes since each began, also of those that were there before.
//
// #3389: one manager of the framework stays open from the first reading of a visit of the tab until `leave`: the tab is left,
// covered or paused, or its window closes. macOS tells it of new and ended connections in between; nothing asks for bytes
// then. It is one a visit because macOS 27.3.1 keeps about 5 kB of each that was destroyed. Never release it after that: another
// macOS may do so itself. Nothing is written down, no name is looked up and nothing is sent.

import Darwin
import Foundation

public struct FlowProgram: Sendable, Equatable {
    public let id: ProcessIdentity, name: String, path: String?
    /// #3650: whose it is; nil: this person's.
    public let user: String?
    public init(id: ProcessIdentity, name: String, path: String? = nil, user: String? = nil) { (self.id, self.name, self.path, self.user) = (id, name, path, user) }
}

/// One connection, or a socket that waits for one.
public struct NetFlow: Sendable, Equatable {
    /// The same one in each reading, and another one's never.
    public let id: String
    public let program: FlowProgram, socket: ProcessSocket
    /// Since it began; nil: not told.
    public let received: UInt64?, sent: UInt64?
    /// #3507: when it began, on a clock of macOS that only goes on; nil: not told.
    public let began: UInt64?
    /// Whose it is, its protocol and both its ends: all that both ways to read tell alike.
    var ends: String {
        func shown(_ address: ProcessSocket.Address?) -> String { address.map { "\($0.host)%\($0.zone) \($0.port)" } ?? "-" }
        return "\(program.id.pid) \(program.id.startSeconds) \(program.id.startMicroseconds) \(socket.kind == .udp ? "u" : "t") \(shown(socket.local)) \(shown(socket.remote))"
    }
    public init(id: String, program: FlowProgram, socket: ProcessSocket, received: UInt64? = nil, sent: UInt64? = nil, began: UInt64? = nil) {
        (self.id, self.program, self.socket, self.received, self.sent, self.began) = (id, program, socket, received, sent, began)
    }
}

public struct FlowReading: Sendable, Equatable {
    public var flows: [NetFlow]
    /// false: from the open files, so no bytes are known.
    public var isCounted: Bool
    /// Of a clock that goes on during sleep.
    public var time: Double
    public init(_ flows: [NetFlow] = [], isCounted: Bool = true, time: Double = 0) { (self.flows, self.isCounted, self.time) = (flows, isCounted, time) }
}

/// As a source gives it: whose it is is not looked at yet.
struct RawFlow: Sendable, Equatable {
    var pid: Int32, socket: ProcessSocket, received: UInt64?, sent: UInt64?
    /// What no other one of the program has.
    var key: String
    var began: UInt64?
}

/// What a reading asks. A test gives its own.
public struct FlowSource: Sendable {
    /// nil: the framework is not there, lacks a symbol, or did not answer.
    var counted: @Sendable () -> [RawFlow]?
    var opened: @Sendable () -> [RawFlow]
    /// nil: another person's, or it has ended.
    var program: @Sendable (Int32) -> FlowProgram?
    var now: @Sendable () -> Double = NetworkReader.monotonicSeconds

    /// Nobody looks for now: what stays open between two readings is closed.
    var leave: @Sendable () -> Void = {}

    /// Another one each time: the visit ends at the latest when nobody has its reader any more.
    public static var live: FlowSource {
        let visit = FlowVisit { NetStatistics.live?.open($0, $1) }
        return FlowSource(counted: { visit.read() }, opened: { FlowFiles.read() }, program: { FlowFiles.program($0) }, leave: { visit.leave() })
    }
}

public struct FlowReader: Sendable {
    let source: FlowSource
    public init(_ source: FlowSource = .live) { self.source = source }

    /// nil: it has ended, or belongs to somebody else.
    public func program(_ pid: Int32) -> FlowProgram? { source.program(pid) }

    /// The tab is left, covered or paused: nothing stays open. Does not wait; the next reading begins anew.
    public func leave() { source.leave() }

    /// Never on the main thread.
    public func read() -> FlowReading {
        // An empty answer may be a refusal: the open files then say whether there is really nothing.
        let counted = source.counted().flatMap { $0.isEmpty ? nil : $0 }, raw = counted ?? source.opened()
        var programs: [Int32: FlowProgram?] = [:], times: [String: Int] = [:]
        let flows = raw.compactMap { one -> NetFlow? in
            let program = programs[one.pid] ?? source.program(one.pid)
            programs[one.pid] = .some(program)
            guard let program else { return nil }
            var id = "\(one.pid) \(program.id.startSeconds) \(program.id.startMicroseconds) \(one.key)"
            let before = times[id, default: 0]
            times[id] = before + 1
            if before > 0 { id += " #\(before + 1)" }
            return NetFlow(id: id, program: program, socket: one.socket, received: counted == nil ? nil : one.received, sent: counted == nil ? nil : one.sent, began: one.began)
        }
        return FlowReading(flows, isCounted: counted != nil || flows.isEmpty, time: source.now())
    }
}

// MARK: - Rates

/// Bytes in a second, from two readings.
public struct FlowRates: Sendable, Equatable {
    public let received: Double, sent: Double
    public init(received: Double, sent: Double) { (self.received, self.sent) = (received, sent) }
}

public struct FlowRateBook: Sendable {
    /// Two readings closer to each other are not compared: the rates shown last stay.
    static let shortest = 0.2
    private var last: [String: (received: UInt64, sent: UInt64)] = [:], time: Double?
    private var rates: [String: FlowRates] = [:]
    public init() {}

    /// By the id of the connection. Without one: it is new, or its bytes are not known.
    public mutating func take(_ reading: FlowReading) -> [String: FlowRates] {
        let seconds = time.map { reading.time - $0 }
        if let seconds, (0..<Self.shortest).contains(seconds) { return rates }
        var now: [String: (received: UInt64, sent: UInt64)] = [:], new: [String: FlowRates] = [:]
        for flow in reading.flows {
            guard let received = flow.received, let sent = flow.sent else { continue }
            now[flow.id] = (received, sent)
            guard let seconds, seconds > 0, let old = last[flow.id], received >= old.received, sent >= old.sent else { continue }
            new[flow.id] = FlowRates(received: Double(received - old.received) / seconds, sent: Double(sent - old.sent) / seconds)
        }
        (last, time, rates) = (now, reading.time, new)
        return new
    }
}

// MARK: - The same connection

/// The framework and the open files have ids of their own. When a reading comes the other way than the one before, a connection
/// that one program has between the same two ends keeps the id it had; of several that look the same nobody can say which is which.
public struct FlowSame: Sendable {
    private var ends: [String: [String]] = [:], given: [String: String] = [:], isCounted: Bool?
    public init() {}

    public mutating func take(_ reading: FlowReading) -> FlowReading {
        var reading = reading, used: Set<String> = [], ids = [String?](repeating: nil, count: reading.flows.count)
        let now = Dictionary(grouping: reading.flows.indices) { reading.flows[$0].ends }
        if let isCounted, isCounted != reading.isCounted {
            for (key, places) in now {
                if places.count == 1, let place = places.first, let old = ends[key], old.count == 1, let id = old.first, used.insert(id).inserted { ids[place] = id }
            }
        }
        var new: [String: String] = [:]
        for (place, flow) in reading.flows.enumerated() {
            var id = ids[place] ?? given[flow.id] ?? flow.id
            if ids[place] == nil { while !used.insert(id).inserted { id += "'" } }
            if id != flow.id { new[flow.id] = id }
            reading.flows[place] = NetFlow(id: id, program: flow.program, socket: flow.socket, received: flow.received, sent: flow.sent, began: flow.began)
        }
        (ends, given, isCounted) = (now.mapValues { $0.map { reading.flows[$0].id } }, new, reading.isCounted)
        return reading
    }
}

// MARK: - One visit of the tab

/// A manager of the framework, as a visit needs it. Each is called on the visit's queue, and calls back there.
struct FlowManager: Sendable {
    typealias Ask = @Sendable (_ done: @escaping @Sendable () -> Void) -> Void
    /// The bytes first: without them the descriptions say 0 for each (measured on macOS 27.3.1).
    let count: Ask, describe: Ask
    let destroy: @Sendable () -> Void
}

/// Where the managers of a process live: one queue for all that is asked and answered, and one reading at a time.
final class FlowLine: Sendable {
    static let live = FlowLine()
    let queue = DispatchQueue(label: "eu.illegible.prosper.flows", qos: .userInitiated), turn = NSLock()
}

/// Keeps one manager from the first reading until `leave`. Everything of it, the framework's own calls also, is on `line.queue`
/// alone; a reading waits for its answer outside, so that a framework that hangs costs the time of a reading and no more.
final class FlowVisit: @unchecked Sendable {
    /// Of a source, by a number that no other one of the manager has; nil: it has ended.
    typealias Tell = @Sendable (_ source: Int, _ flow: RawFlow?) -> Void
    typealias Open = @Sendable (DispatchQueue, @escaping Tell) -> FlowManager?
    private final class Answer: @unchecked Sendable {        // `flows` is written before the signal, and read after it
        let came = DispatchSemaphore(value: 0)
        var flows: [RawFlow]?
    }
    private let line: FlowLine, seconds: Double, open: Open
    private var manager: FlowManager?, round = 0, isLeft = false
    /// The reading that runs, and what it was told: nothing lands in one that is over.
    private var reading: Answer?, told: [Int: RawFlow] = [:]

    init(line: FlowLine = .live, seconds: Double = 3, open: @escaping Open) { (self.line, self.seconds, self.open) = (line, seconds, open) }

    /// Nobody has the reader any more, so no reading runs.
    deinit { if let manager { line.queue.async { manager.destroy() } } }

    /// nil: there is no framework, or no answer in time. Then the manager goes, and the next reading makes another.
    func read() -> [RawFlow]? {
        line.turn.withLock {
            let answer = Answer()
            line.queue.async { self.begin(answer) }
            let isWhole = answer.came.wait(timeout: .now() + seconds) == .success
            line.queue.async { self.end(isWhole) }           // before the next one begins
            return isWhole ? answer.flows : nil
        }
    }

    /// Nobody looks. A reading that runs ends first. The next one makes another manager.
    func leave() {
        line.queue.async { if self.reading == nil { self.drop() } else { self.isLeft = true } }
    }

    private func begin(_ answer: Answer) {
        (reading, told, isLeft) = (answer, [:], false)
        if manager == nil {
            round += 1
            manager = open(line.queue) { [weak self, round] in self?.take($0, $1, of: round) }
        }
        guard let manager else { return finish(answer) }
        manager.count { [weak self] in
            guard let self, reading === answer else { return }
            self.manager?.describe { [weak self] in
                guard let self, reading === answer else { return }
                // In the order in which the sources came: of two that look the same, each keeps its id.
                answer.flows = told.sorted { $0.key < $1.key }.map(\.value)
                finish(answer)
            }
        }
    }

    private func take(_ source: Int, _ flow: RawFlow?, of manager: Int) {
        guard manager == round, reading != nil else { return }
        told[source] = flow
    }

    private func finish(_ answer: Answer) {
        (reading, told) = (nil, [:])
        answer.came.signal()
    }

    private func end(_ isWhole: Bool) {
        (reading, told) = (nil, [:])
        if !isWhole || isLeft { drop() }
    }

    private func drop() {
        round += 1                       // what the old one still says is nobody's
        isLeft = false
        manager?.destroy()
        manager = nil
    }
}

// MARK: - The framework

/// NetworkStatistics, as much of it as a reading needs.
final class NetStatistics: @unchecked Sendable {         // only constants after init
    static let path = "/System/Library/PrivateFrameworks/NetworkStatistics.framework/NetworkStatistics"
    static let live = NetStatistics(symbol: { name in
        library.flatMap { dlsym($0, name) }
    })
    private nonisolated(unsafe) static let library = dlopen(path, RTLD_NOW | RTLD_LOCAL)

    enum Call: String, CaseIterable {
        case create = "NStatManagerCreate", addTCP = "NStatManagerAddAllTCP", addUDP = "NStatManagerAddAllUDP"
        case onDescription = "NStatSourceSetDescriptionBlock", onEnd = "NStatSourceSetRemovedBlock", count = "NStatManagerQueryAllSources", ask = "NStatManagerQueryAllSourcesDescriptions", destroy = "NStatManagerDestroy"
    }
    enum Key: String, CaseIterable {
        case pid = "PID", received = "RxBytes", sent = "TxBytes", state = "TCPState", local = "Local", remote = "Remote", provider = "Provider", start = "StartAbsoluteTime"
        var symbol: String { "kNStatSrcKey" + rawValue }
    }
    static let states: [(name: String, state: Int32)] = [
        ("Closed", TSI_S_CLOSED), ("Listen", TSI_S_LISTEN), ("SynSent", TSI_S_SYN_SENT), ("SynReceived", TSI_S_SYN_RECEIVED), ("Established", TSI_S_ESTABLISHED),
        ("CloseWait", TSI_S__CLOSE_WAIT), ("FinWait1", TSI_S_FIN_WAIT_1), ("Closing", TSI_S_CLOSING), ("LastAck", TSI_S_LAST_ACK), ("FinWait2", TSI_S_FIN_WAIT_2), ("TimeWait", TSI_S_TIME_WAIT),
    ]
    static func symbol(ofState name: String) -> String { "kNStatSrcTCPState" + name }
    static var symbols: [String] { Call.allCases.map(\.rawValue) + Key.allCases.map(\.symbol) + states.map { symbol(ofState: $0.name) } }

    private let calls: [Call: UnsafeMutableRawPointer], words: FlowWords

    /// nil: one of them is missing.
    init?(symbol: (String) -> UnsafeMutableRawPointer?) {
        var calls: [Call: UnsafeMutableRawPointer] = [:], keys: [Key: String] = [:], states: [String: Int32] = [:]
        func text(_ name: String) -> String? { symbol(name).flatMap { $0.load(as: Optional<CFString>.self) as String? } }
        for one in Call.allCases {
            guard let found = symbol(one.rawValue) else { return nil }
            calls[one] = found
        }
        for key in Key.allCases {
            guard let found = text(key.symbol) else { return nil }
            keys[key] = found
        }
        for one in Self.states {
            guard let found = text(Self.symbol(ofState: one.name)) else { return nil }
            states[found] = one.state
        }
        (self.calls, words) = (calls, FlowWords(keys: keys, states: states))
    }

    /// A new manager, for everything TCP and UDP. On `queue`, where it also calls back.
    func open(_ queue: DispatchQueue, _ tell: @escaping FlowVisit.Tell) -> FlowManager? {
        typealias Create = @convention(c) (CFAllocator?, DispatchQueue, AnyObject) -> UnsafeMutableRawPointer?
        typealias Plain = @convention(c) (UnsafeMutableRawPointer) -> Void
        typealias WithBlock = @convention(c) (UnsafeMutableRawPointer, AnyObject) -> Void
        guard let create = calls[.create], let addTCP = calls[.addTCP], let addUDP = calls[.addUDP], let onDescription = calls[.onDescription], let onEnd = calls[.onEnd],
              let count = calls[.count], let ask = calls[.ask], let destroy = calls[.destroy] else { return nil }
        let words = words, setText = unsafeBitCast(onDescription, to: WithBlock.self), setEnd = unsafeBitCast(onEnd, to: WithBlock.self)
        var last = 0
        let onNew: @convention(block) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { source, _ in
            guard let source else { return }
            last += 1
            let number = last            // the framework can put a new source where an old one was
            let onText: @convention(block) (CFDictionary?) -> Void = { text in
                if let text = text as? [String: Any], let flow = words.flow(text) { tell(number, flow) }
            }
            let onGone: @convention(block) () -> Void = { tell(number, nil) }
            setText(source, unsafeBitCast(onText, to: AnyObject.self))
            setEnd(source, unsafeBitCast(onGone, to: AnyObject.self))
        }
        guard let made = unsafeBitCast(create, to: Create.self)(kCFAllocatorDefault, queue, unsafeBitCast(onNew, to: AnyObject.self)) else { return nil }
        for add in [addTCP, addUDP] { unsafeBitCast(add, to: Plain.self)(made) }
        nonisolated(unsafe) let manager = made               // the closures below are called on `queue` alone
        func asking(_ call: UnsafeMutableRawPointer) -> FlowManager.Ask {
            let call = unsafeBitCast(call, to: WithBlock.self)
            return { done in
                let onDone: @convention(block) () -> Void = { done() }
                call(manager, unsafeBitCast(onDone, to: AnyObject.self))
            }
        }
        let end = unsafeBitCast(destroy, to: Plain.self)
        return FlowManager(count: asking(count), describe: asking(ask), destroy: { end(manager) })
    }
}

/// What the framework says of one connection, read by the names that it gives itself.
struct FlowWords: Sendable {
    let keys: [NetStatistics.Key: String], states: [String: Int32]

    /// nil: neither TCP nor UDP, or nobody's.
    func flow(_ all: [String: Any]) -> RawFlow? {
        func number(_ key: NetStatistics.Key) -> NSNumber? { keys[key].flatMap { all[$0] as? NSNumber } }
        func address(_ key: NetStatistics.Key) -> (ProcessSocket.Address?, isFour: Bool)? { keys[key].flatMap { all[$0] as? Data }.flatMap(Self.address) }
        guard let pid = number(.pid)?.int32Value, pid > 0, let provider = keys[.provider].flatMap({ all[$0] as? String }) else { return nil }
        let isUDP = provider.hasPrefix("UDP")
        guard isUDP || provider.hasPrefix("TCP"), let near = address(.local) else { return nil }
        let far = address(.remote)
        var socket = ProcessSocket(family: near.isFour || far?.isFour == true ? .ipv4 : .ipv6, kind: isUDP ? .udp : .tcp, local: near.0, remote: far?.0)
        if !isUDP, let state = keys[.state].flatMap({ all[$0] as? String }).flatMap({ states[$0] }) {
            (socket.tcp, socket.state) = (.init(state), .init(tcp: state))
        }
        func shown(_ address: ProcessSocket.Address?) -> String { address.map { "\($0.host)%\($0.zone) \($0.port)" } ?? "-" }
        // Of TCP the time when it began is enough, and its addresses can still come. One UDP socket can have several.
        let start = number(.start)?.uint64Value
        let key = "\(isUDP ? "u" : "t") \(start.map(String.init) ?? shown(near.0))" + (isUDP || start == nil ? " " + shown(far?.0) : "")
        return RawFlow(pid: pid, socket: socket, received: number(.received)?.uint64Value, sent: number(.sent)?.uint64Value, key: key, began: start)
    }

    /// A sockaddr_in or sockaddr_in6. nil: neither. No address: all of them, and no port yet.
    static func address(_ data: Data) -> (ProcessSocket.Address?, isFour: Bool)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return nil }
        let port = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        var six = in6_addr(), isFour = false
        switch Int32(bytes[1]) {
        case AF_INET:
            isFour = true
            withUnsafeMutableBytes(of: &six) { six in for n in 0..<4 { six[12 + n] = bytes[4 + n] } }
        case AF_INET6 where bytes.count >= 24:
            withUnsafeMutableBytes(of: &six) { $0.copyBytes(from: bytes[8..<24]) }
            // The number of the interface stands behind the address here, inside it in the kernel.
            if bytes.count >= 28, bytes[8] == 0xFE, bytes[9] & 0xC0 == 0x80, bytes[10] == 0, bytes[11] == 0 {
                withUnsafeMutableBytes(of: &six) { ($0[2], $0[3]) = (bytes[25], bytes[24]) }
            }
        default: return nil
        }
        let host = ProcessSocket.host(six, isIPv4: isFour)
        return (host.isAny && port == 0 ? nil : .init(host: host.text, port: port, isAny: host.isAny, zone: host.zone), host.isFour)
    }
}

// MARK: - The open files

enum FlowFiles {
    static func program(_ pid: Int32) -> FlowProgram? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { return nil }
        func text<Value>(_ value: Value) -> String { withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        let path = ProcessSource.livePath(pid)
        return FlowProgram(id: ProcessIdentity(pid: pid, startSeconds: Int(truncatingIfNeeded: info.pbi_start_tvsec), startMicroseconds: Int32(truncatingIfNeeded: info.pbi_start_tvusec)),
                           name: ProcessTable.name(short: text(info.pbi_comm), path: path), path: path)
    }

    /// Every program of this person. Empty: the list could not be read.
    static func pids() -> [pid_t] {
        let stride = MemoryLayout<pid_t>.stride, room = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard room > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(room) / stride + 64)
        let filled = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * stride))
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled) / stride).filter { $0 > 0 }
    }

    /// Every program of this person, one after the other.
    static func read() -> [RawFlow] {
        pids().flatMap { flows(of: $0, ProcessFileReading.read($0, only: [PROX_FDTYPE_SOCKET])?.files ?? []) }
    }

    static func flows(of pid: Int32, _ files: [ProcessOpenFile]) -> [RawFlow] {
        files.compactMap { file -> RawFlow? in
            guard let socket = file.socket, socket.family == .ipv4 || socket.family == .ipv6, socket.kind == .tcp || socket.kind == .udp else { return nil }
            return RawFlow(pid: pid, socket: socket, received: nil, sent: nil, key: "f \(file.id) \(socket.generation)")
        }
    }
}

extension ProcessSocket {
    /// #3678: the kernel's id of this connection, from the open files of its program now. nil: none of them has these two ends, or more
    /// than one has.
    public func connectionID(of pid: Int32) -> UInt64? {
        connectionID(in: FlowFiles.flows(of: pid, ProcessFileReading.read(pid, only: [PROX_FDTYPE_SOCKET])?.files ?? []).map(\.socket))
    }
    func connectionID(in open: [ProcessSocket]) -> UInt64? {
        guard kind == .tcp, local != nil, remote != nil else { return nil }
        let same = Set(open.filter { $0.kind == .tcp && $0.tcp == .established && $0.local == local && $0.remote == remote }.map(\.connectionID))
        return same.count == 1 ? same.first.flatMap { $0 == 0 ? nil : $0 } : nil
    }
}

// MARK: - Names

/// The names of the addresses at the other ends, asked for only through `want`. Each address is asked once while it is there.
public final class FlowNames: @unchecked Sendable {      // everything under the lock
    public enum Name: Sendable, Equatable { case asking, nameless, found(String) }
    public typealias Reverse = @Sendable (NetAddress, _ isWanted: @escaping @Sendable () -> Bool, _ done: @escaping @Sendable (String?) -> Void) -> Void
    private let reverse: Reverse, lock = NSLock()
    private var names: [NetAddress: Name] = [:], round = 0

    /// macOS's own resolver, as in the window of Traceroute.
    public convenience init() { self.init(reverse: NetTrace.liveReverse) }
    public init(reverse: @escaping Reverse) { self.reverse = reverse }

    /// What is known of these; the others are forgotten. `onNew`: a name has come, on any thread.
    public func want(_ addresses: Set<NetAddress>, onNew: @escaping @Sendable () -> Void) -> [NetAddress: Name] {
        let (all, new, now) = lock.withLock { () -> ([NetAddress: Name], [NetAddress], Int) in
            names = names.filter { addresses.contains($0.key) }
            let new = addresses.filter { names[$0] == nil }
            for one in new { names[one] = .asking }
            return (names, Array(new), round)
        }
        for one in new {
            reverse(one, { [weak self] in self?.isAsking(one, now) == true }) { [weak self] name in
                if self?.take(one, name, now) == true { onNew() }
            }
        }
        return all
    }

    /// Nobody looks: what is not answered yet is not asked any more.
    public func rest() {
        lock.withLock {
            round += 1
            names = names.filter { $0.value != .asking }
        }
    }
    public func forget() {
        lock.withLock { (round, names) = (round + 1, [:]) }
    }

    private func isAsking(_ one: NetAddress, _ asked: Int) -> Bool { lock.withLock { asked == round && names[one] == .asking } }
    private func take(_ one: NetAddress, _ name: String?, _ asked: Int) -> Bool {
        let name = name.flatMap(NetText.cleanName)
        return lock.withLock {
            guard asked == round, names[one] == .asking else { return false }
            names[one] = name.map(Name.found) ?? .nameless
            return true
        }
    }
}
