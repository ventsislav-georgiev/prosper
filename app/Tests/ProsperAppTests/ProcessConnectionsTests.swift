import AppKit
import Darwin
import ProsperClipboard
import ProsperEngineKernel
import SwiftUI
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

private typealias Address = ProcessSocket.Address

/// Documentation addresses only.
private func tcp(_ number: Int32, _ local: UInt16 = 52_114, to remote: Address? = Address(host: "192.0.2.4", port: 443), _ state: ProcessSocket.TCP = .established,
                 host: String = "198.51.100.5", object: UInt64? = nil, generation: UInt64 = 0) -> ProcessOpenFile {
    let isAny = host == "0.0.0.0" || host == "::"
    var socket = ProcessSocket(family: host.contains(":") ? .ipv6 : .ipv4, kind: .tcp, local: isAny && local == 0 ? nil : Address(host: host, port: local, isAny: isAny), remote: remote)
    (socket.tcp, socket.generation) = (state, generation)
    return ProcessOpenFile(number, .socket, socket: socket, canRead: true, canWrite: true, object: object ?? UInt64(number))
}
private func listener(_ number: Int32, _ port: UInt16, host: String = "0.0.0.0") -> ProcessOpenFile { tcp(number, port, to: nil, .listen, host: host) }
private func udp(_ number: Int32, _ port: UInt16, host: String = "0.0.0.0", isAny: Bool = true) -> ProcessOpenFile {
    ProcessOpenFile(number, .socket, socket: ProcessSocket(family: host.contains(":") ? .ipv6 : .ipv4, kind: .udp, local: Address(host: host, port: port, isAny: isAny)), object: UInt64(number))
}
private let noNames = ProcessServices { nil }
private let noon = Date(timeIntervalSince1970: 1_800_000_000)

/// #3135: what a socket's numbers become.
final class ProcessConnectionReadingTests: XCTestCase {
    private func made(_ files: [ProcessOpenFile], _ services: ProcessServices = noNames) -> ProcessConnectionRows {
        var times = ProcessSocketTimes()
        return ProcessConnectionRows(ProcessFileReading(files), &times, now: noon, services)
    }
    private func cell(_ row: PlainListRow?, _ column: ProcessConnectionColumn) -> PlainListCell? {
        guard let row, let place = ProcessConnectionColumn.allCases.firstIndex(of: column), row.cells.indices.contains(place) else { return nil }
        return row.cells[place]
    }
    /// The columns that are shown without a choice.
    private func usual(_ row: PlainListRow?) -> [String] { ProcessConnectionColumn.allCases.prefix(6).map { cell(row, $0)?.text ?? "-" } }

    /// As the kernel gives it: 16 bytes for an address, the ports the other way round.
    private func kernel(_ kind: Int = SOCKINFO_TCP, vflag: UInt8, near: [UInt8] = [], far: [UInt8] = [], ports: (UInt16, UInt16) = (0, 0), state: Int32 = 0, protocol number: Int32? = nil) -> socket_fdinfo {
        var info = socket_fdinfo(), ini = in_sockinfo()
        func put(_ bytes: [UInt8], _ address: inout in6_addr) {
            withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: [UInt8](repeating: 0, count: 16 - bytes.count) + bytes) }
        }
        put(near, &ini.insi_laddr.ina_6)
        put(far, &ini.insi_faddr.ina_6)
        (ini.insi_vflag, ini.insi_lport, ini.insi_fport, ini.insi_gencnt) = (vflag, Int32(ports.0.bigEndian), Int32(ports.1.bigEndian), 77)
        (info.psi.soi_kind, info.psi.soi_family) = (Int32(kind), vflag == 1 ? AF_INET : AF_INET6)
        info.psi.soi_protocol = number ?? (kind == SOCKINFO_TCP ? IPPROTO_TCP : IPPROTO_UDP)
        if kind == SOCKINFO_TCP {
            (info.psi.soi_proto.pri_tcp.tcpsi_ini, info.psi.soi_proto.pri_tcp.tcpsi_state) = (ini, state)
        } else {
            info.psi.soi_proto.pri_in = ini
        }
        return info
    }

    func testBothProtocolsInBothFamilies() throws {
        let four: [UInt8] = [198, 51, 100, 5], far: [UInt8] = [192, 0, 2, 4], six: [UInt8] = [0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [7]
        let link: [UInt8] = [0xFE, 0x80, 0, 1] + [UInt8](repeating: 0, count: 11) + [1]
        var local = socket_fdinfo(), system = socket_fdinfo()
        (local.psi.soi_kind, local.psi.soi_family, system.psi.soi_kind) = (Int32(SOCKINFO_UN), AF_UNIX, Int32(SOCKINFO_KERN_CTL))
        let infos = [kernel(vflag: 1, near: four, far: far, ports: (52_114, 443), state: TSI_S_ESTABLISHED),
                     kernel(vflag: 2, near: six, far: six, ports: (52_115, 443), state: TSI_S__CLOSE_WAIT),
                     kernel(vflag: 3, ports: (8_080, 0), state: TSI_S_LISTEN),
                     kernel(vflag: 2, near: [0xFF, 0xFF] + four, far: [0xFF, 0xFF] + far, ports: (52_116, 443), state: TSI_S_TIME_WAIT),
                     kernel(vflag: 1),
                     kernel(SOCKINFO_IN, vflag: 1, near: four, ports: (5_353, 0)),
                     kernel(SOCKINFO_IN, vflag: 2, near: link, ports: (5_354, 0)),
                     kernel(SOCKINFO_IN, vflag: 1, near: four, far: far, protocol: IPPROTO_ICMP),
                     local, system]
        let numbers = infos.indices.map { proc_fdinfo(proc_fd: Int32($0), proc_fdtype: UInt32(PROX_FDTYPE_SOCKET)) } + [proc_fdinfo(proc_fd: 50, proc_fdtype: UInt32(PROX_FDTYPE_VNODE))]
        let calls = ProcessFileCalls(list: { _ in numbers }, file: { _, _ in XCTFail("a file can wait for a disk"); return .refused },
                                     socket: { _, number in infos.indices.contains(Int(number)) ? .given(infos[Int(number)]) : .closed })
        let reading = try XCTUnwrap(ProcessFileReading.read(7, only: [PROX_FDTYPE_SOCKET], calls)), rows = made(reading.files).rows
        XCTAssertEqual(rows.map(usual), [
            ["198.51.100.5", "52114", "192.0.2.4", "443", "TCP", "Established"],
            ["2001:db8::7", "52115", "2001:db8::7", "443", "TCP6", "Close wait"],
            ["::", "8080", "", "", "TCP6", "Listen"],
            ["198.51.100.5", "52116", "192.0.2.4", "443", "TCP", "Time wait"],
            ["0.0.0.0", "", "", "", "TCP", "Closed"],
            ["198.51.100.5", "5353", "", "", "UDP", ""],
            ["fe80::1%lo0", "5354", "", "", "UDP6", ""],
            ["198.51.100.5", "", "192.0.2.4", "", "IP 1", ""],
        ], "local and system sockets are no connections")
        XCTAssertEqual(rows.map(\.spoken), ["TCP, 192.0.2.4 port 443, established", "TCP6, 2001:db8::7 port 443, close wait", "TCP6, local :: port 8080, listen", "TCP, 192.0.2.4 port 443, time wait",
                                            "TCP, local 0.0.0.0, closed", "UDP, local 198.51.100.5 port 5353", "UDP6, local fe80::1%lo0 port 5354", "IP 1, 192.0.2.4"])
        XCTAssertEqual(rows.map { cell($0, .family)?.text }, ["IPv4", "IPv6", "IPv6", "IPv4", "IPv4", "IPv4", "IPv6", "IPv4"])
        XCTAssertEqual(rows.map { cell($0, .number)?.text }, (0..<8).map { String($0) })
        for row in rows { for place in row.cells.indices where row.cells[place].text.isEmpty { XCTAssertFalse(row.cells[place].hint?.isEmpty ?? true, "\(row.spoken), an empty place says why") } }
        XCTAssertEqual(cell(rows.first, .local)?.hint, nil)
        XCTAssertEqual(cell(rows.dropFirst(2).first, .local)?.hint, "Every address of this Mac.")
        XCTAssertEqual(cell(rows.dropFirst(4).first, .local)?.hint, "It has no address yet.")
        XCTAssertEqual(rows.map { ProcessConnectionColumn.remoteAddress($0) }, ["192.0.2.4", "2001:db8::7", nil, "192.0.2.4", nil, nil, nil, "192.0.2.4"])

        // The only one there was, closed between the two calls: no answer would read as a refusal.
        let one = [proc_fdinfo](numbers.prefix(1))
        XCTAssertEqual(ProcessFileReading.read(7, only: [PROX_FDTYPE_SOCKET], ProcessFileCalls(list: { _ in one }, socket: { _, _ in .closed }))?.files, [])
        XCTAssertTrue(ProcessFileReading.read(7, only: [PROX_FDTYPE_SOCKET], ProcessFileCalls(list: { _ in nil })) == nil, "refused")
    }

    func testEachState() {
        let states = (Int32(-1)...12).map { ProcessSocket.TCP($0) }
        XCTAssertEqual(states.map(\.title), ["Unknown", "Closed", "Listen", "SYN sent", "SYN received", "Established", "Close wait", "FIN wait 1", "Closing", "Last ACK", "FIN wait 2", "Time wait", "Unknown", "Unknown"])
        XCTAssertEqual(Set(states.map(\.hint)).count, 14, "each its own words; an unknown one has its number")
        XCTAssertEqual(ProcessSocket.TCP.closeWait.hint, "The other side has closed. The program has not yet.")
        let rows = made(states.enumerated().map { tcp(Int32($0), 52_114, $1) }).rows
        XCTAssertEqual(rows.compactMap { $0.spoken.components(separatedBy: ", ").last }, ["unknown", "closed", "listen", "SYN sent", "SYN received", "established", "close wait", "FIN wait 1", "closing", "last ACK",
                                                                                      "FIN wait 2", "time wait", "unknown", "unknown"])
        var untold = tcp(3)
        untold.socket?.tcp = nil
        XCTAssertEqual(cell(made([untold]).rows.first, .state)?.text, ProcessCellContent.dash)
    }

    @MainActor func testPortsSortAsNumbersAndAddressesByTheirBytes() {
        let list = PlainList(name: "connections", columns: ProcessConnectionColumn.all, usual: ProcessConnectionColumn.usual, then: ProcessConnectionColumn.then)
        func far(_ host: String) -> Address { Address(host: host, port: 443) }
        list.show(made([tcp(1, 10_000, to: far("203.0.113.9")), tcp(2, 9_000, to: far("2001:db8::10")), tcp(3, 9_000, to: far("203.0.113.10")), tcp(4, 9_000, to: far("203.0.113.9")),
                        tcp(5, 443, to: far("2001:db8::9")), listener(6, 80), tcp(7, 0, to: nil, .closed, host: "0.0.0.0"), tcp(8, 9_000, to: nil, .closed)]).rows)
        func seen(_ column: ProcessConnectionColumn) -> [String] { list.visible.map { cell($0, column)?.text ?? "-" } }
        XCTAssertEqual(seen(.localPort), ["80", "443", "9000", "9000", "9000", "9000", "10000", ""], "the smallest first, none last")
        XCTAssertEqual(seen(.number), ["6", "5", "4", "3", "2", "8", "1", "7"], "equal ports by the other address")
        list.click("remote")
        XCTAssertEqual(seen(.remote), ["203.0.113.9", "203.0.113.9", "203.0.113.10", "2001:db8::9", "2001:db8::10", "", "", ""])
        list.click("remote")
        XCTAssertEqual(seen(.remote).prefix(3), ["2001:db8::10", "2001:db8::9", "203.0.113.10"])
        let sorted = ["9.0.0.1", "10.0.0.1", "10.0.0.2", "::", "::1", "2001:db8::a", "2001:db8:0:1::", "fe80::1%en0", "fe80::1%en1", "no address"]
        XCTAssertEqual(sorted.reversed().sorted { ProcessConnection.key($0) < ProcessConnection.key($1) }, sorted)
    }

    func testServices() {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let services = ProcessServices {
            reads.withLock { $0 += 1 }
            usleep(200)
            return Data("https 443/tcp\ndomain 53/udp\nother 53/tcp\nlate 50000/tcp\n".utf8)
        }
        let rows = made([tcp(1), tcp(2, 9_999), udp(3, 53), listener(4, 53)], services).rows
        XCTAssertEqual(rows.map { cell($0, .remoteService)?.text }, ["https", "https", "", ""])
        XCTAssertEqual(rows.map { cell($0, .localService)?.text }, ["", "", "domain", "other"])
        XCTAssertEqual(cell(rows.dropFirst().first, .localService)?.hint, "This Mac's list has no name for port 9999.")
        XCTAssertTrue(services.name(0, isUDP: false) == nil && services.name(50_000, isUDP: false) == nil && services.name(443, isUDP: true) == nil)
        DispatchQueue.concurrentPerform(iterations: 64) { n in
            let name = services.name([443, 53, 7_000, 8_000][n % 4], isUDP: false)
            if name != ["https", "other", nil, nil][n % 4] { XCTFail("\(n): \(name ?? "none")") }
        }
        XCTAssertEqual(reads.withLock { $0 }, 1, "the file is read once")
        // The Mac's own file, and nothing else.
        XCTAssertEqual([ProcessServices.live.name(443, isUDP: false), ProcessServices.live.name(53, isUDP: true)], ["https", "domain"])
    }

    func testFirstSeenGoesWithTheSocket() {
        var times = ProcessSocketTimes()
        func seen(_ files: [ProcessOpenFile], after seconds: Double) -> [PlainListCell?] {
            ProcessConnectionRows(ProcessFileReading(files), &times, now: noon + seconds, noNames).rows.map { cell($0, .firstSeen) }
        }
        func time(_ seconds: Double) -> String { (noon + seconds).formatted(date: .omitted, time: .standard) }
        XCTAssertEqual(seen([tcp(1)], after: 0).map { $0?.text }, ["before " + time(0)])
        let two = seen([tcp(1), tcp(2)], after: 7)
        XCTAssertEqual(two.map { $0?.text }, ["before " + time(0), time(7)])
        XCTAssertEqual(two.last??.hint, "Less than a minute ago (\(ProcessGeneralContent.time(noon + 7)))")
        XCTAssertEqual(seen([tcp(1), tcp(2)], after: 150).last??.hint, "2 minutes ago (\(ProcessGeneralContent.time(noon + 7)))")
        XCTAssertEqual(seen([tcp(1), tcp(2)], after: 160).last??.hint, "2 minutes ago (\(ProcessGeneralContent.time(noon + 7)))", "the same row for a while")
        XCTAssertEqual(seen([tcp(1, object: 9), tcp(2, generation: 5)], after: 200).map { $0?.text }, [time(200), time(200)], "the same numbers, other sockets")
        XCTAssertEqual(times.all?.count, 2, "gone with the row")
        XCTAssertEqual(seen([tcp(1)], after: 210).map { $0?.text }, [time(210)])
        XCTAssertEqual(ProcessConnection.age(noon, now: noon - 5), ProcessGeneralContent.time(noon), "the clock was set back")
        XCTAssertEqual(times.all?.values.first?.isBefore, false)
        var late = ProcessSocketTimes()
        late.take([], at: noon)
        late.take(["1"], at: noon + 1)
        XCTAssertEqual(late.all?["1"]?.isBefore, false, "the first reading had none")
    }

    func testStatusLine() {
        func state(_ files: [ProcessOpenFile], total: Int? = nil) -> ProcessConnectionsState {
            let reading = ProcessFileReading(files, total: total)
            return ProcessConnectionsState(files.compactMap(ProcessConnection.init), of: reading)
        }
        let all = (0..<8).map { tcp($0) } + (8..<11).map { listener($0, 8_000 + UInt16($0)) } + [udp(11, 5_353)]
        XCTAssertEqual(state(all).status, "12 connections: 8 established, 3 listening, 1 other")
        XCTAssertEqual(state(all).hint, "TCP, Established: 8\nTCP, Listen: 3\nUDP: 1")
        XCTAssertEqual([state([tcp(1)]).status, state([udp(1, 53)]).status], ["1 connection: 1 established", "1 connection: 1 other"])
        XCTAssertEqual([state([]).status, state([]).instead], ["", "There are no network connections to display."])
        let untold = ProcessOpenFile(9, .socket)
        XCTAssertEqual(state([tcp(1), untold], total: 5_000).status, "1 connection: 1 established. macOS does not tell of 1 more socket. Only the first 2 of \(5_000.formatted()) sockets are read")
        XCTAssertEqual(state([untold, untold]).instead, "There are no network connections to display. macOS does not tell of 2 more sockets.")
    }

    /// The only row that asks macOS: this process, 127.0.0.1, a port that the system picks.
    func testTheConnectionsOfThisProcess() throws {
        var opened: [Int32] = []
        defer { for one in opened { close(one) } }
        func socket() throws -> Int32 {
            let new = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            try XCTSkipIf(new < 0, "no socket")
            opened.append(new)
            return new
        }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        (address.sin_len, address.sin_family, address.sin_addr.s_addr) = (UInt8(size), sa_family_t(AF_INET), UInt32(INADDR_LOOPBACK).bigEndian)
        func with(_ call: (UnsafeMutablePointer<sockaddr>) -> Int32) -> Bool {
            withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0) } } == 0
        }
        let server = try socket(), client = try socket()
        XCTAssertTrue(with { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } && Darwin.listen(server, 4) == 0 && with { Darwin.getsockname(server, $0, &size) })
        let port = UInt16(bigEndian: address.sin_port)
        XCTAssertTrue(with { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) })
        let me = try ProcessDetailSource.record(getpid()).get().id, source = ProcessDetailSource.live { _, _ in nil }
        func read() throws -> [ProcessConnection] { try XCTUnwrap(source.sockets(me).value).files.compactMap(ProcessConnection.init) }
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), first = try read()
        print("CONNECTIONS live: \(first.count), read in \(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6) ms (debug build)")
        let one = try XCTUnwrap(first.first { $0.file.number == server }), other = try XCTUnwrap(first.first { $0.file.number == client })
        XCTAssertEqual(one.spoken, "TCP, local 127.0.0.1 port \(port), listen")
        XCTAssertEqual(other.spoken, "TCP, 127.0.0.1 port \(port), established")
        let again = try read()
        XCTAssertEqual(again.filter { [server, client].contains($0.file.number) }.map(\.id).sorted(), [one.id, other.id].sorted(), "the same socket is the same row")
        XCTAssertGreaterThan(other.socket.generation, 0)
        opened.removeAll { $0 == client }
        close(client)
        let next = try socket()
        XCTAssertTrue(with { Darwin.connect(next, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) })
        let new = try XCTUnwrap(read().first { $0.file.number == next })
        XCTAssertNotEqual(new.socket.generation, other.socket.generation)
        XCTAssertNotEqual(new.id, other.id, "its number \(client), now \(next)")
    }
}

/// #3135: the page in its window. None is shown, no real process is read.
@MainActor
final class ProcessConnectionsPageTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests

    private func rig(_ page: ProcessPage = .connections) -> Files.Rig {
        let r = Files.Rig()
        (r.page, r.clock) = (page, noon)
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func opened(_ r: Files.Rig, _ sockets: [ProcessOpenFile]) async throws -> (ProcessDetailModel, NSWindow) {
        r.sockets.answer = .given(ProcessFileReading(sockets))
        return try await Files.opened(r)
    }
    private func next(_ r: Files.Rig, _ model: ProcessDetailModel, _ sockets: [ProcessOpenFile], at time: Double) async {
        r.clock = noon + time
        r.sockets.answer = .given(ProcessFileReading(sockets, time: time))
        await Files.next(r, model)
    }
    private func text(_ row: PlainListRow, _ column: ProcessConnectionColumn) -> String {
        ProcessConnectionColumn.allCases.firstIndex(of: column).flatMap { row.cells.indices.contains($0) ? row.cells[$0].text : nil } ?? "-"
    }
    private func seen(_ model: ProcessDetailModel) -> [String] {
        model.connections.visible.map { text($0, .number) + ($0.mark == .new ? "+" : $0.mark == .ended ? "-" : "") }
    }
    private func firsts(_ model: ProcessDetailModel) -> [String] { model.connections.visible.map { text($0, .firstSeen) } }
    private func time(_ seconds: Double) -> String { (noon + seconds).formatted(date: .omitted, time: .standard) }

    func testItReadsOnlyWhileItIsOnScreenAndKeepsFirstSeen() async throws {
        let r = rig(.general), (model, window) = try await opened(r, [tcp(3, 1_000)])
        await Files.next(r, model)
        XCTAssertEqual(r.sockets.reads, 0, "another page")
        model.turn(to: .connections)
        await eventually("at once") { model.live.connections.status == "1 connection: 1 established" }
        await next(r, model, [tcp(3, 1_000), tcp(4, 2_000)], at: 1)
        XCTAssertEqual(seen(model), ["3", "4+"])
        XCTAssertEqual(firsts(model), ["before " + time(0), time(1)])
        XCTAssertEqual(r.files.reads, 0, "Open Files is not asked")
        model.connections.filter = "2000"
        await next(r, model, [tcp(3, 1_000), tcp(4, 2_000)], at: 2)
        XCTAssertEqual(firsts(model), [time(1)])
        model.connections.filter = ""
        var reads = r.sockets.reads
        model.turn(to: .files)
        XCTAssertEqual(seen(model), ["3", "4"], "no mark waits on another page")
        await Files.next(r, model)
        XCTAssertEqual(r.sockets.reads, reads)
        r.clock = noon + 60
        r.sockets.answer = .given(ProcessFileReading([tcp(3, 1_000), tcp(4, 2_000), tcp(5, 3_000)], time: 60))
        model.turn(to: .connections)
        await eventually("back") { r.sockets.reads > reads && !model.isAskingConnections }
        XCTAssertEqual(seen(model), ["3", "4", "5"], "nothing is marked after a gap")
        XCTAssertEqual(firsts(model), ["before " + time(0), time(1), time(60)])
        // The number 4 is another socket now.
        await next(r, model, [tcp(3, 1_000), tcp(4, 2_000, object: 99), tcp(5, 3_000)], at: 61)
        XCTAssertEqual(Set(seen(model)), ["3", "4+", "4-", "5"])
        XCTAssertEqual(model.connections.visible.first { $0.mark == .new }.map { text($0, .firstSeen) }, time(61))
        XCTAssertEqual(model.connections.visible.first { $0.mark == .ended }.map { text($0, .firstSeen) }, time(1))

        reads = r.sockets.reads
        r.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.sockets.reads, reads, "covered")
        r.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        await eventually("seen again") { r.sockets.reads > reads && !model.isAskingConnections }
        XCTAssertEqual(firsts(model), ["before " + time(0), time(61), time(60)])
        window.close()
        reads = r.sockets.reads
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.sockets.reads, reads, "closed")
    }

    func testClosedDuringAReading() async throws {
        let r = rig()
        r.sockets.held = true
        XCTAssertTrue(r.windows.open(r.row) == nil)
        await eventually("it reads") { r.sockets.reads == 1 }
        weak var model = r.windows.model(r.row.id)
        XCTAssertEqual(model?.live.connections.instead, "Reading the network connections\u{2026}")
        r.windows.window(r.row.id)?.close()
        await eventually("no model is left, though the call has not come back") { model == nil }
    }

    /// Open Files waits for a disk that is gone.
    func testAStuckDiskDoesNotHoldThisPage() async throws {
        let r = rig(.files)
        r.files.held = true
        r.sockets.answer = .given(ProcessFileReading([tcp(3)]))
        XCTAssertTrue(r.windows.open(r.row) == nil)
        let model = try XCTUnwrap(r.windows.model(r.row.id))
        await eventually("it reads") { r.files.reads == 1 }
        model.turn(to: .connections)
        await eventually("alive") { model.live.connections.status == "1 connection: 1 established" }
        XCTAssertTrue(model.isAskingFiles)
        r.sockets.answer = .given(ProcessFileReading([tcp(3), tcp(4)], time: 1))
        await eventually("and again") {
            r.fake.go()
            return model.live.connections.status == "2 connections: 2 established"
        }
        XCTAssertTrue(model.isAskingFiles && r.files.reads == 1)
        // A slow one here is not asked twice.
        r.sockets.held = true
        await eventually("held") { r.fake.go(); return model.isAskingConnections }
        try await Task.sleep(for: .milliseconds(40))
        let reads = r.sockets.reads
        for _ in 0..<3 { r.fake.go(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(r.sockets.reads, reads)
    }

    func testRefusedNoneAndEnded() async throws {
        let r = rig(), (model, _) = try await opened(r, [])
        XCTAssertEqual([model.live.connections.instead, model.live.connections.status], ["There are no network connections to display.", ""])
        r.sockets.answer = .not(.belongsTo("root"))
        await Files.next(r, model)
        XCTAssertEqual(model.live.connections.instead, "Not told: it belongs to root")
        await next(r, model, [tcp(3)], at: 1)
        XCTAssertEqual(seen(model), ["3"])
        r.sockets.answer = .not(.ended)
        await Files.next(r, model)
        r.fake.look = .ended
        await Files.next(r, model)
        XCTAssertTrue(model.ended != nil && model.live.connections.instead == nil)
        XCTAssertEqual(seen(model), ["3"], "the last list stays")

        let late = rig(.general), (gone, _) = try await opened(late, [])
        late.fake.look = .ended
        await Files.next(late, gone)
        gone.turn(to: .connections)
        XCTAssertEqual(gone.live.connections.instead, "Not known: it ended before this was read")
    }

    /// #3181
    func testPingAndTracerouteInTheRowMenu() async throws {
        let r = rig(), long = "2001:db8:1111:2222:3333:4444:5555:6666"
        let all = [listener(3, 80), tcp(4, 3_000), tcp(5, 4_000, to: Address(host: long, port: 443), host: "2001:db8::5"), tcp(6, 5_000, to: Address(host: "127.0.0.1", port: 80)),
                   tcp(7, 6_000, to: Address(host: "::1", port: 80), host: "2001:db8::5"), tcp(8, 7_000, to: Address(host: "fe80::1", port: 80, zone: "gone9"), host: "2001:db8::5")]
        let (model, window) = try await opened(r, all)
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        var asked: [String] = [], refusal: String?
        r.windows.openNet = { asked.append("\($0.title) \($1.whom)"); return refusal }
        func items(_ row: Int) -> [ProcessMenuItem] { controller.menu(row: row, column: 1).items.filter { ["Ping", "Traceroute"].contains($0.title) }.compactMap { $0 as? ProcessMenuItem } }
        let off = [0: "nobody is at the other end", 3: "127.0.0.1 is this Mac itself", 4: "::1 is this Mac itself", 5: "this Mac no longer has the interface of this address"]
        for (row, why) in off {
            XCTAssertEqual(items(row).map(\.isEnabled), [false, false], why)
            XCTAssertEqual(items(row).map(\.toolTip), ["Ping is not possible: \(why)", "Traceroute is not possible: \(why)"])
        }
        items(1).forEach { $0.press() }
        items(2).forEach { $0.press() }
        XCTAssertEqual(asked, ["Ping 192.0.2.4", "Traceroute 192.0.2.4", "Ping \(long)", "Traceroute \(long)"])
        XCTAssertEqual(items(1).first?.toolTip, "Open a window that pings 192.0.2.4 every second")
        XCTAssertTrue(model.connections.notSaved == nil)
        refusal = ProcessPingWindows.full
        items(1).first?.press()
        XCTAssertEqual(model.connections.notSaved, refusal, "told under the list")
        // The connection goes while the menu is open: the menu still means the address it opened on.
        let open = items(1)
        refusal = nil
        await next(r, model, [listener(3, 80)], at: 1)
        open.first?.press()
        XCTAssertEqual(asked.last, "Ping 192.0.2.4")
        XCTAssertTrue(model.connections.notSaved == nil)
        table.selectAll(nil)
        let several = controller.menu(row: -1, column: 1).items.filter { ["Ping", "Traceroute"].contains($0.title) }
        XCTAssertEqual(several.map(\.isEnabled), [false, false])
        XCTAssertEqual(several.first?.toolTip, "Ping is not possible: select one connection")
    }

    /// #3184
    func testWhoisInTheRowMenu() async throws {
        let r = rig(), hosts = ["192.0.2.4", "10.0.0.7", "127.0.0.1", "2001:db8::7", "fd00::1"]
        let (_, window) = try await opened(r, [listener(3, 80)] + hosts.enumerated().map { place, host in
            tcp(Int32(4 + place), UInt16(3_000 + place), to: Address(host: host, port: 443), host: host.contains(":") ? "2001:db8::5" : "198.51.100.5")
        })
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        var asked: [String] = []
        r.windows.openNet = { asked.append("\($0.title) \($1.whom)"); return nil }
        let items = (0..<6).map { row in controller.menu(row: row, column: 1).items.first { $0.title == "Whois" } as? ProcessMenuItem }
        XCTAssertEqual(items.map { $0?.isEnabled }, [false, true, false, false, true, false])
        XCTAssertEqual(items.map { $0?.toolTip }, ["Whois is not possible: nobody is at the other end", "Open a window that asks public whois servers, unencrypted, about 192.0.2.4", "Whois is not possible: 10.0.0.7 is not a public address",
                                                   "Whois is not possible: 127.0.0.1 is this Mac itself", "Open a window that asks public whois servers, unencrypted, about 2001:db8::7", "Whois is not possible: fd00::1 is not a public address"])
        let ping = controller.menu(row: 2, column: 1).items.first { $0.title == "Ping" }
        XCTAssertEqual(ping?.isEnabled, true, "a private address can still be pinged")
        items.forEach { if $0?.isEnabled == true { $0?.press() } }
        XCTAssertEqual(asked, ["Whois 192.0.2.4", "Whois 2001:db8::7"])
    }

    func testTheRowsAndTheirMenu() async throws {
        let r = rig(), all = [tcp(4, 3_000), listener(3, 80), tcp(5, 4_000, to: Address(host: "2001:db8::7", port: 443), .closeWait, host: "2001:db8::5")]
        let (model, window) = try await opened(r, all)
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController), list = model.connections
        XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Local address", "Local port \u{2191}", "Remote address", "Remote port", "Protocol", "State"])
        XCTAssertTrue(table.tableColumns.allSatisfy { $0.headerToolTip?.isEmpty == false })
        XCTAssertEqual(controller.columnMenu().items.map(\.title), ["Local address", "Local port", "Remote address", "Remote port", "Protocol", "State", "Local service", "Remote service", "Family", "First seen", "Number", "", "Column Sets",
                                                                    "Usual Columns"])
        XCTAssertEqual((table.rowView(atRow: 1, makeIfNecessary: true) as? ProcessRowView)?.accessibilityLabel(), "TCP, 192.0.2.4 port 443, established")
        func menu(_ row: Int) throws -> ProcessMenuItem {
            let menu = controller.menu(row: row, column: 1)
            XCTAssertEqual(menu.items.dropFirst().map(\.title), ["Ping", "Traceroute", "Whois", "", "Copy", "Copy \"Local port\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
            return try XCTUnwrap(menu.items.first as? ProcessMenuItem)
        }
        XCTAssertEqual(try (0..<3).map { try menu($0).isEnabled }, [false, true, true], "nobody is at the other end of the first")
        XCTAssertEqual(try menu(1).title, "Copy Remote Address")
        defer { Pasteboard.general.clearContents() }
        try menu(1).press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "192.0.2.4")
        table.selectAll(nil)
        XCTAssertEqual(try menu(0).title, "Copy Remote Addresses")
        try menu(0).press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "192.0.2.4\n2001:db8::7")
        table.selectRowIndexes([2], byExtendingSelection: false)
        table.copy(nil)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "2001:db8::5\t4000\t2001:db8::7\t443\tTCP6\tClose wait")
        list.filter = "tcp6 db8"
        XCTAssertEqual(seen(model), ["5"])
        list.toggle("firstSeen")
        XCTAssertEqual(r.kept["connections"]?.shown.last, "firstSeen")
        XCTAssertEqual(PlainListLayout(stored: r.kept["connections"]?.kept), list.layout)
        XCTAssertTrue(r.kept["files"] == nil && ProcessPage(stored: "connections") == .connections)
    }

    func testNothingIsCutButLongAddresses() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let r = rig(), long = "2001:db8:1234:5678:9abc:def0:1234:5678"
            let (model, window) = try await opened(r, [tcp(1, 1, to: Address(host: long, port: 65_535), .synReceived, host: long)] + (0..<60).map {
                tcp(1_000 + $0, 50_000 + UInt16($0), to: Address(host: "203.0.113.200", port: 65_535), .synReceived, host: "198.51.100.200")
            })
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            for smallest in [false, true] {
                if smallest { window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size)) }
                await Files.settle(window)
                let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
                let addresses = table.tableColumns.filter { ["local", "remote"].contains($0.identifier.rawValue) }.map(\.width)
                XCTAssertLessThanOrEqual((addresses.max() ?? 0) - (addresses.min() ?? 0), 1, "both have the same room")
                XCTAssertGreaterThan(clip.bounds.height, sz(200))
                XCTAssertEqual(table.numberOfRows, 61)
                for (row, column) in [0, 1, 60].flatMap({ row in (0..<table.numberOfColumns).map { (row, $0) } }) {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView)
                    cell.layoutSubtreeIfNeeded()
                    if row == 0, column == 0 || column == 2 {
                        XCTAssertEqual(cell.label.lineBreakMode, .byTruncatingMiddle)
                    } else {
                        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width + 1, cell.label.frame.width, "\(cell.label.stringValue) at \(size)")
                    }
                }
            }
            for column in ProcessConnectionColumn.all {
                let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width
                XCTAssertLessThanOrEqual(title, sz(column.width) - sz(12), "\(column.title) with its arrow at \(size)")
                if size == 1 { print("HEADER", column.title, title, "of", column.width - 12) }
            }
            r.done()
        }
    }

    /// Nothing here asks the table for a row: that would make one that the page does not show.
    func testRowsThatComeLaterCanBeSeen() async throws {
        let r = rig(), (model, window) = try await opened(r, [])
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first)
        for (time, count) in [3, 8, 2, 0, 5].enumerated() {
            r.off = [.new, .ended]
            await next(r, model, (0..<count).map { tcp(Int32($0), 1_000 + UInt16($0)) }, at: Double(time + 1))
            await Files.settle(window)
            var seen: [String] = []
            table.enumerateAvailableRowViews { row, n in
                if !row.isHidden, row.alphaValue == 1, n < table.numberOfRows { seen.append((row.view(atColumn: 1) as? PlainListCellView)?.label.stringValue ?? "-") }
            }
            XCTAssertEqual(seen.sorted(), (0..<count).map { String(1_000 + $0) }, "reading \(time + 1)")
        }
    }
}
