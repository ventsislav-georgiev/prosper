// #3179: whois. First whois.iana.org, then the server its answer names, and so on.
//
// A referral is text from a stranger. So: port 43 only, at most 5, none to a server seen before, and none to an address that is
// not public. That is judged on the address that is then dialled, never on the name, and the name is not looked up again.

import Foundation
import Network

public enum NetWhoisProblem: Equatable, Sendable {
    case notAnAddressOrName
    case lookup(NetTargetError)
    case notPublic, oddPort, notWhois, tooManyReferrals
    case cannotConnect(String), slowToConnect, slowToRead, brokeOff, tooLong, noAnswer

    public var sentence: String {
        switch self {
        case .notAnAddressOrName: "This is not an address or a name."
        case let .lookup(why): why.sentence
        case .notPublic: "This server is not on the public internet, so it was not asked."
        case .oddPort: "This server is on another port than the one for whois, so it was not asked."
        case .notWhois: "The answer names something that is not a whois server, so it was not asked."
        case .tooManyReferrals: "The request was passed on more than \(NetWhois.mostReferrals) times."
        case let .cannotConnect(why): "No connection: \(why)."
        case .slowToConnect: "Connecting took too long."
        case .slowToRead: "The server took too long to send its whole answer."
        case .brokeOff: "The connection broke off before the end of the answer."
        case .tooLong: "The answer is longer than 1 MB and was cut here."
        case .noAnswer: "The server gave no answer."
        }
    }
}

public struct NetWhoisAnswer: Equatable, Sendable {
    public let server: String
    /// Plain text without control characters. From a stranger: show it as it is, never as markup.
    public let text: String
    /// Why the text is not whole.
    public let problem: NetWhoisProblem?
}

public enum NetWhoisStep: Equatable, Sendable {
    case connecting(to: String)
    case referred(by: String, to: String)
    case answer(NetWhoisAnswer)
    /// `server` nil: nothing was asked.
    case failed(server: String?, NetWhoisProblem)
    /// The last step; the later answers first.
    case finished([NetWhoisAnswer])
}

enum NetWhoisEvent: Sendable {
    case connected, received([UInt8]), ended, failed(String)
}

protocol NetWhoisConnection: AnyObject, Sendable {
    /// Events come on another thread, never inside this call.
    func start(_ event: @escaping @Sendable (NetWhoisEvent) -> Void)
    func send(_ bytes: [UInt8])
    func close()
}

/// `start` and `stop` belong to one thread, the main one: after `stop` there no step comes any more.
public final class NetWhois: @unchecked Sendable {
    typealias Dialer = @Sendable (NetAddress, UInt16) -> (any NetWhoisConnection)?

    public static let firstServer = "whois.iana.org", port: UInt16 = 43, mostReferrals = 5, mostBytes = 1 << 20
    static let connectTime = 15.0, readTime = 30.0
    /// For one of several addresses, so that a dead one leaves time for the next.
    static let addressTime = 5.0

    private let clock: NetClock, resolve: NetLookup.Resolver, dial: Dialer, out: NetHandOver<NetWhoisStep>
    private let lock = NSLock()
    private var current: Int?
    /// Counts connections, lookups and their ends: whatever an earlier one still says is not ours any more.
    private var stage = 0
    private var query: [UInt8] = []
    private var server = "", seen: Set<String> = [], referrals = 0
    private var addresses: ArraySlice<NetAddress> = [], deadline = 0.0, lastProblem: NetWhoisProblem?
    private var connection: (any NetWhoisConnection)?, isConnected = false
    private var timer: NetClock.Cancel?
    private var data: [UInt8] = []
    private var answers: [NetWhoisAnswer] = []

    public convenience init() { self.init(clock: .live()) }

    init(clock: NetClock, resolve: @escaping NetLookup.Resolver = NetLookup.live, dial: @escaping Dialer = NetLiveWhoisConnection.dial,
         deliver: @escaping NetDeliver = netDeliverOnMain) {
        self.clock = clock; self.resolve = resolve; self.dial = dial; out = NetHandOver(deliver)
    }

    deinit { stop() }

    /// Starts anew, also when a request is under way.
    public func start(_ target: NetTarget, onStep: @escaping @Sendable (NetWhoisStep) -> Void) {
        stop()
        let r = out.begin(onStep)
        guard let line = Self.query(target) else {
            out.post(.failed(server: nil, .notAnAddressOrName), r)
            return out.post(.finished([]), r)
        }
        lock.withLock {
            current = r
            query = line; seen = []; referrals = 0; answers = []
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

    /// The one line that is sent. nil when it would hold anything but visible ASCII, whoever built the target.
    static func query(_ target: NetTarget) -> [UInt8]? {
        let text = switch target {
        case let .address(a): NetAddress(bytes: a.bytes)?.text ?? ""   // the zone is this Mac's business
        case let .name(n): n
        }
        guard !text.isEmpty, text.utf8.count <= 253, text.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else { return nil }
        return Array(text.utf8) + [13, 10]
    }

    /// The later answer first, then the first one with its server.
    public static func text(_ answers: [NetWhoisAnswer]) -> String {
        answers.enumerated().map { i, a in
            (i == 0 ? "" : i == answers.count - 1 ? "Original request to \(a.server):\n\n" : "The answer of \(a.server) before that:\n\n") + a.text + (a.problem.map { "\n\n" + $0.sentence } ?? "")
        }.joined(separator: "\n\n")
    }

    // Everything below runs under the lock, except where a function takes it.

    /// Nothing under way, nothing open, no timer.
    private func rest() {
        stage += 1
        timer?(); timer = nil
        connection?.close(); connection = nil
        isConnected = false
        addresses = []; data = []
    }

    private func begin(_ r: Int) {
        lock.withLock {
            guard current == r else { return }
            contact(Self.firstServer, r)
        }
    }

    private func fail(_ why: NetWhoisProblem, _ r: Int) {
        out.post(.failed(server: server, why), r)
        finish(r)
    }

    private func finish(_ r: Int) {
        rest()
        current = nil
        out.post(.finished(answers), r)
    }

    private func contact(_ name: String, _ r: Int) {
        rest()
        server = name
        seen.insert(name)
        lastProblem = nil
        out.post(.connecting(to: name), r)
        deadline = clock.now() + Self.connectTime
        let s = stage
        if let a = NetAddress(name) {
            addresses = [a]
            return dialNext(r)
        }
        timer = clock.after(Self.connectTime) { [weak self] in self?.connectTimeout(r, s) }
        _ = clock.after(0) { [weak self, resolve] in
            guard self?.isCurrent(r, s) == true else { return }
            resolve(name) { [weak self] in self?.resolved($0, r, s) }
        }
    }

    private func isCurrent(_ r: Int, _ s: Int) -> Bool { lock.withLock { current == r && stage == s } }

    private func resolved(_ result: NetResolved, _ r: Int, _ s: Int) {
        lock.withLock {
            guard current == r, stage == s else { return }
            switch result {
            case let .failure(e): fail(.lookup(e), r)
            case let .success(all):
                guard !all.isEmpty else { return fail(.lookup(.noSuchName), r) }
                addresses = all[...]
                dialNext(r)
            }
        }
    }

    /// The next address that may be dialled; the only place that dials.
    private func dialNext(_ r: Int) {
        stage += 1
        timer?(); timer = nil
        connection?.close(); connection = nil
        let s = stage, left = deadline - clock.now()
        while let a = addresses.popFirst() {
            guard a.isPublic else { continue }
            guard let c = dial(a, Self.port) else { continue }
            connection = c
            let time = addresses.contains(where: \.isPublic) ? min(Self.addressTime, left) : left
            timer = clock.after(max(0.001, time)) { [weak self] in self?.connectTimeout(r, s) }
            c.start { [weak self] in self?.happened($0, r, s) }
            return
        }
        fail(lastProblem ?? .notPublic, r)
    }

    private func connectTimeout(_ r: Int, _ s: Int) {
        lock.withLock {
            guard current == r, stage == s, !isConnected else { return }   // cancelled too late, it can come after the connection
            lastProblem = .slowToConnect
            guard clock.now() < deadline - 0.01, !addresses.isEmpty else { return fail(.slowToConnect, r) }
            dialNext(r)
        }
    }

    private func readTimeout(_ r: Int, _ s: Int) {
        lock.withLock {
            guard current == r, stage == s else { return }
            settle(.slowToRead, r)
        }
    }

    private func happened(_ event: NetWhoisEvent, _ r: Int, _ s: Int) {
        lock.withLock {
            guard current == r, stage == s else { return }
            switch event {
            case .connected:
                guard !isConnected else { return }
                isConnected = true
                timer?()
                timer = clock.after(Self.readTime) { [weak self] in self?.readTimeout(r, s) }   // for the whole answer
                connection?.send(query)
            case let .received(bytes):
                let room = Self.mostBytes - data.count
                data += bytes.prefix(room)
                if bytes.count > room { settle(.tooLong, r) }
            case .ended: settle(nil, r)
            case let .failed(why):
                if isConnected { return settle(.brokeOff, r) }
                lastProblem = .cannotConnect(why)
                dialNext(r)
            }
        }
    }

    /// The connection is over. The text is made outside the lock: a long one takes a while, and `stop` must not wait for it.
    private func settle(_ problem: NetWhoisProblem?, _ r: Int) {
        let got = data
        rest()
        guard !got.isEmpty else { return fail(problem == .slowToRead || problem == .brokeOff ? problem! : .noAnswer, r) }
        let s = stage, name = server
        timer = clock.after(0) { [weak self] in
            let answer = NetWhoisAnswer(server: name, text: NetText.decode(got, isCut: problem != nil), problem: problem)
            let next = problem == nil ? Self.referral(answer.text) : nil   // half an answer may name half a server
            self?.answered(answer, next, r, s)
        }
    }

    private func answered(_ answer: NetWhoisAnswer, _ next: Referral?, _ r: Int, _ s: Int) {
        lock.withLock {
            guard current == r, stage == s else { return }
            answers.insert(answer, at: 0)
            out.post(.answer(answer), r)
            switch next {
            case nil: finish(r)
            case let .refused(why):
                out.post(.failed(server: nil, why), r)
                finish(r)
            case let .server(name):
                // Many servers name themselves: that is the end of the way, not a failure.
                guard !seen.contains(name) else { return finish(r) }
                guard referrals < Self.mostReferrals else { return fail(.tooManyReferrals, r) }
                referrals += 1
                out.post(.referred(by: server, to: name), r)
                contact(name, r)
            }
        }
    }

    enum Referral: Equatable {
        case server(String), refused(NetWhoisProblem)
    }

    /// The first line that names another server: IANA writes "refer:" and "whois:", registries "Whois Server:" and "Registrar WHOIS
    /// Server:", ARIN "ReferralServer:".
    static func referral(_ text: String) -> Referral? {
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"),
                  ["refer", "whois", "whois server", "registrar whois server", "referralserver"]
                    .contains(line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return server(value) }
        }
        return nil
    }

    private static func server(_ value: String) -> Referral {
        var rest = value.lowercased()
        if let mark = rest.range(of: "://") {
            guard rest[..<mark.lowerBound] == "whois" else { return .refused(.notWhois) }
            rest = String(rest[mark.upperBound...])
        }
        rest = String(rest.prefix { $0 != "/" })
        if NetAddress(rest) == nil, let colon = rest.lastIndex(of: ":"), rest.last != "]" {
            guard rest[rest.index(after: colon)...] == "43" else { return .refused(.oddPort) }
            rest = String(rest[..<colon])
        }
        switch NetTarget.parse(rest) {
        case let .success(.address(a)): return .server(a.text)
        case let .success(.name(n)): return .server(n)
        case .failure: return .refused(.notWhois)
        }
    }
}

/// One TCP connection to exactly the address given, past any proxy of the system.
final class NetLiveWhoisConnection: NetWhoisConnection, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "net-whois", qos: .userInitiated)

    @Sendable static func dial(_ a: NetAddress, _ port: UInt16) -> (any NetWhoisConnection)? {
        let data = Data(a.bytes)
        let host = a.isV6 ? IPv6Address(data).map { NWEndpoint.Host.ipv6($0) } : IPv4Address(data).map { NWEndpoint.Host.ipv4($0) }
        guard let host, let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let p = NWParameters.tcp
        p.preferNoProxies = true
        return NetLiveWhoisConnection(NWConnection(host: host, port: port, using: p))
    }

    private init(_ c: NWConnection) { connection = c }
    deinit { connection.cancel() }

    func start(_ event: @escaping @Sendable (NetWhoisEvent) -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                event(.connected)
                self?.read(event)
            case let .waiting(e), let .failed(e): event(.failed(Self.text(e)))   // waiting: refused or no way there, for now
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ bytes: [UInt8]) { connection.send(content: Data(bytes), completion: .contentProcessed { _ in }) }
    func close() { connection.cancel() }

    private func read(_ event: @escaping @Sendable (NetWhoisEvent) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isEnd, error in
            if let data, !data.isEmpty { event(.received(Array(data))) }
            if let error { return event(.failed(Self.text(error))) }
            if isEnd { return event(.ended) }
            self?.read(event)
        }
    }

    private static func text(_ e: NWError) -> String {
        if case let .posix(code) = e { return String(cString: strerror(code.rawValue)) }
        return "the system gave no reason"
    }
}
