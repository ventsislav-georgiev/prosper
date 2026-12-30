import Darwin
import Foundation
import StatsCore
import SwiftUI

/// #3135: the columns of the Connections page, in their usual order. The raw value is what is stored.
enum ProcessConnectionColumn: String, CaseIterable, Sendable {
    case local, localPort, remote, remotePort, `protocol`, state, localService, remoteService, family, firstSeen, number

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: localPort.rawValue, ascending: true), then = PlainListLayout.Sort(column: remote.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .local: PlainListColumn(id: rawValue, title: "Local address", hint: "The address of this Mac that it uses. 0.0.0.0 and :: are all of them.", width: 118, isWide: true, isCutInMiddle: true)
        case .localPort: PlainListColumn(id: rawValue, title: "Local port", hint: "The port on this Mac.", width: 86, isRight: true)
        case .remote: PlainListColumn(id: rawValue, title: "Remote address", hint: "The address at the other end.", width: 118, isWide: true, isCutInMiddle: true)
        case .remotePort: PlainListColumn(id: rawValue, title: "Remote port", hint: "The port at the other end.", width: 100, isRight: true)
        case .protocol: PlainListColumn(id: rawValue, title: "Protocol", hint: "TCP or UDP; with a 6 over IPv6.", width: 78)
        case .state: PlainListColumn(id: rawValue, title: "State", hint: "How far a TCP connection is.", width: 96)
        case .localService: PlainListColumn(id: rawValue, title: "Local service", hint: "What the local port is usually for, from this Mac's own list.", width: 110, isUsual: false)
        case .remoteService: PlainListColumn(id: rawValue, title: "Remote service", hint: "What the remote port is usually for, from this Mac's own list.", width: 120, isUsual: false)
        case .family: PlainListColumn(id: rawValue, title: "Family", hint: "IPv4 or IPv6.", width: 68, isUsual: false)
        case .firstSeen: PlainListColumn(id: rawValue, title: "First seen", hint: "When this window first saw it.", width: 132, isUsual: false)
        case .number: PlainListColumn(id: rawValue, title: "Number", hint: "The number that the program uses for it: its file descriptor.", width: 74, isRight: true, isUsual: false)
        }
    }

    /// What Copy Remote Address copies; nil: it has none.
    static func remoteAddress(_ row: PlainListRow) -> String? {
        guard let place = allCases.firstIndex(of: .remote), row.cells.indices.contains(place) else { return nil }
        let text = row.cells[place].text
        return text.isEmpty ? nil : text
    }
}

extension ProcessConnectionColumn {
    /// #3181: whom Ping and Traceroute ask, or why there is nobody.
    static func remoteAddress(_ rows: [PlainListRow]) -> Result<NetAddress, ProcessNetTool.Refusal> {
        guard let row = rows.first, rows.count == 1 else { return .failure(.init("select one connection")) }
        guard let text = remoteAddress(row) else { return .failure(.init("nobody is at the other end")) }
        return NetAddress(text).map { .success($0) } ?? .failure(.init("this Mac no longer has the interface of this address"))
    }
}

/// One IPv4 or IPv6 socket as the page shows it.
struct ProcessConnection {
    let file: ProcessOpenFile, socket: ProcessSocket
    private var isSix: Bool { socket.family == .ipv6 }

    /// nil: a socket of another kind, or one of which macOS tells nothing.
    init?(_ file: ProcessOpenFile) {
        guard let socket = file.socket, socket.family == .ipv4 || socket.family == .ipv6 else { return nil }
        (self.file, self.socket) = (file, socket)
    }

    var id: String { "\(file.id) \(socket.generation)" }

    var protocolName: String {
        switch socket.kind {
        case .tcp: isSix ? "TCP6" : "TCP"
        case .udp: isSix ? "UDP6" : "UDP"
        case .other(let number): "IP \(number)"
        }
    }

    private var localPort: UInt16 { socket.local?.port ?? 0 }
    private var remotePort: UInt16 { socket.remote?.port ?? 0 }
    private var localHost: String { socket.local.map(Self.shown) ?? (isSix ? "::" : "0.0.0.0") }
    private var remoteHost: String? { socket.remote.flatMap { $0.isAny ? nil : Self.shown($0) } }
    private static func shown(_ address: ProcessSocket.Address) -> String { address.host + (address.zone.isEmpty ? "" : "%" + address.zone) }

    /// By the bytes, IPv4 first: as text 10.0.0.1 would stand before 9.0.0.1.
    static func key(_ address: String) -> String {
        let parts = address.split(separator: "%", maxSplits: 1), host = parts.first.map(String.init) ?? ""
        func hex<Value>(_ value: Value) -> String {
            withUnsafeBytes(of: value) { $0.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() }
        }
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET, host, &four) == 1 { return "4" + hex(four) }
        if inet_pton(AF_INET6, host, &six) == 1 { return "6" + hex(six) + (parts.count > 1 ? "%" + parts[1] : "") }
        return "7" + host
    }

    private var noRemote: String {
        if socket.tcp == .listen { return "It waits for others: nobody is at the other end yet." }
        return socket.kind == .udp ? "It has no fixed other end." : "It is not connected."
    }

    private func service(_ port: UInt16, _ none: String, _ services: ProcessServices?) -> PlainListCell {
        guard port > 0 else { return PlainListCell(none: none) }
        guard let services else { return PlainListCell(unknown: "The names are read while the program runs and one of the service columns is shown.") }
        guard socket.kind == .tcp || socket.kind == .udp, let name = services.name(port, isUDP: socket.kind == .udp).map(ProcessText.shown), !name.isEmpty else {
            return PlainListCell(none: "This Mac's list has no name for port \(port).")
        }
        return PlainListCell(name, hint: "Port \(port) is usually for this. The program can use it for something else.")
    }

    func cell(_ column: ProcessConnectionColumn, _ seen: ProcessSocketTimes.Seen, now: Date, _ services: ProcessServices?) -> PlainListCell {
        func port(_ port: UInt16, _ none: String) -> PlainListCell { port > 0 ? PlainListCell(String(port), Double(port)) : PlainListCell(none: none) }
        let noPort = "It has no port yet."
        switch column {
        case .local:
            let isAny = socket.local?.isAny ?? true
            return PlainListCell(localHost, sortedBy: Self.key(localHost), hint: !isAny ? nil : localPort > 0 ? "Every address of this Mac." : "It has no address yet.")
        case .localPort: return port(localPort, noPort)
        case .remote: return remoteHost.map { PlainListCell($0, sortedBy: Self.key($0)) } ?? PlainListCell(none: noRemote)
        case .remotePort: return port(remotePort, noRemote)
        case .protocol: return PlainListCell(protocolName)
        case .state:
            if let tcp = socket.tcp { return PlainListCell(tcp.title, hint: tcp.hint) }
            return socket.kind == .tcp ? PlainListCell(unknown: "macOS does not tell this.") : PlainListCell(none: "Only TCP has a state.")
        case .localService: return service(localPort, noPort, services)
        case .remoteService: return service(remotePort, noRemote, services)
        case .family: return PlainListCell(isSix ? "IPv6" : "IPv4")
        case .firstSeen:
            let time = seen.at.formatted(date: .omitted, time: .standard)
            return PlainListCell((seen.isBefore ? "before " : "") + time, seen.at.timeIntervalSince1970,
                                 hint: (seen.isBefore ? "It was there at the first reading. " : "") + Self.age(seen.at, now: now))
        case .number: return PlainListCell(String(file.number), Double(file.number))
        }
    }

    /// Without the seconds: they would make every row another one at each reading.
    static func age(_ time: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(time)
        return seconds >= 0 && seconds < 60 ? "Less than a minute ago (\(ProcessGeneralContent.time(time)))" : ProcessGeneralContent.started(time, now: now)
    }

    /// "TCP, 192.0.2.4 port 443, established"; without another end its own.
    var spoken: String {
        let (host, port) = remoteHost.map { ($0, remotePort) } ?? ("local " + localHost, localPort)
        return [protocolName, host + (port > 0 ? " port \(port)" : ""), socket.tcp?.spoken ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension ProcessSocket.TCP {
    var title: String {
        switch self {
        case .listen: "Listen"
        case .synSent: "SYN sent"
        case .synReceived: "SYN received"
        case .established: "Established"
        case .finWait1: "FIN wait 1"
        case .finWait2: "FIN wait 2"
        case .closeWait: "Close wait"
        case .closing: "Closing"
        case .lastACK: "Last ACK"
        case .timeWait: "Time wait"
        case .closed: "Closed"
        case .other: "Unknown"
        }
    }
    /// In the middle of a sentence.
    fileprivate var spoken: String {
        switch self {
        case .synSent, .synReceived, .finWait1, .finWait2: title
        case .lastACK: "last ACK"
        default: title.lowercased()
        }
    }
    var hint: String {
        switch self {
        case .listen: "The program waits for others to connect."
        case .synSent: "The program has asked for a connection. There is no answer yet."
        case .synReceived: "The other side has asked for a connection. It is being made."
        case .established: "Connected: both sides can send."
        case .finWait1: "The program has closed. The other side has not confirmed it yet."
        case .finWait2: "The program has closed, and the other side knows. It has not closed yet."
        case .closeWait: "The other side has closed. The program has not yet."
        case .closing: "Both sides have closed at the same time. The last confirmation is missing."
        case .lastACK: "Both sides have closed. The other side has not confirmed it yet."
        case .timeWait: "Both sides have closed. macOS waits a moment for data that comes late."
        case .closed: "There is no connection."
        case .other(let number): "A state that Prosper does not know (\(number))."
        }
    }
}

/// When this window first saw each socket, for as long as it has a row.
struct ProcessSocketTimes: Equatable, Sendable {
    /// `isBefore`: it was there at the first reading, and may be much older.
    struct Seen: Equatable, Sendable { let at: Date, isBefore: Bool }
    /// nil: nothing was read yet.
    private(set) var all: [String: Seen]?

    mutating func take(_ ids: [String], at now: Date) {
        let old = all
        all = Dictionary(ids.map { ($0, old?[$0] ?? Seen(at: now, isBefore: old == nil)) }, uniquingKeysWith: { first, _ in first })
    }
}

/// What the page shows beside the rows.
enum ProcessConnectionsState: Equatable, Sendable {
    /// `left`: what the list lacks, if anything.
    case late, given(status: String, hint: String, left: String), none(left: String), not(String)
    /// #3303: a reading is on the page.
    var isGiven: Bool {
        switch self {
        case .given, .none: true
        case .late, .not: false
        }
    }

    init(_ all: [ProcessConnection], of reading: ProcessFileReading) {
        let untold = reading.files.count { $0.kind == .socket && $0.socket == nil }
        let left = [untold == 0 ? nil : "macOS does not tell of \(untold.formatted()) more \(untold == 1 ? "socket" : "sockets")",
                    reading.isCut ? "Only the first \(reading.files.count.formatted()) of more than \(reading.total.formatted()) sockets are read"
                        : reading.total > reading.files.count ? "Only the first \(reading.files.count.formatted()) of \(reading.total.formatted()) sockets are read" : nil]
            .compactMap { $0 }.joined(separator: ". ")
        guard !all.isEmpty else { self = .none(left: left); return }
        let established = all.count { $0.socket.tcp == .established }, listening = all.count { $0.socket.tcp == .listen }
        let parts = [(established, "established"), (listening, "listening"), (all.count - established - listening, "other")].filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }
        let kinds = Dictionary(all.map { ([$0.protocolName, $0.socket.tcp?.title].compactMap { $0 }.joined(separator: ", "), 1) }, uniquingKeysWith: +)
        self = .given(status: "\(all.count.formatted()) \(all.count == 1 ? "connection" : "connections"): \(parts.joined(separator: ", "))",
                      hint: kinds.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.formatted())" }.joined(separator: "\n"), left: left)
    }

    var status: String { if case .given(let status, _, let left) = self { status + (left.isEmpty ? "" : ". " + left) } else { "" } }
    var hint: String { if case .given(_, let hint, _) = self { hint } else { "" } }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the network connections\u{2026}"
        case .given: nil
        case .none(let left): "There are no network connections to display." + (left.isEmpty ? "" : " \(left).")
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessConnectionRows: Equatable, Sendable {
    let rows: [PlainListRow], state: ProcessConnectionsState

    /// No `services`: neither of their columns is shown, and no name is asked for.
    init(_ reading: ProcessFileReading, _ times: inout ProcessSocketTimes, now: Date, _ services: ProcessServices?) {
        let all = reading.files.compactMap(ProcessConnection.init)
        times.take(all.map(\.id), at: now)
        let seen = times.all ?? [:]
        rows = all.map { one in
            let id = one.id, seen = seen[id] ?? .init(at: now, isBefore: false)
            return PlainListRow(id: id, cells: ProcessConnectionColumn.allCases.map { one.cell($0, seen, now: now, services) }, spoken: one.spoken)
        }
        state = ProcessConnectionsState(all, of: reading)
    }
}

struct ProcessConnectionsPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList

    var body: some View { PlainListView(list: list, instead: live.connections.instead, status: live.connections.status, statusHint: live.connections.hint) }
}
