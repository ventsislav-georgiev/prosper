import AppKit
import Darwin
import ProsperClipboard
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func file(_ number: Int32, _ path: String, _ kind: ProcessOpenFile.Kind = .file, read: Bool = true, write: Bool = false, object: UInt64 = 0) -> ProcessOpenFile {
    ProcessOpenFile(number, kind, name: path, isPath: true, canRead: read, canWrite: write, object: object)
}
private func pipe(_ number: Int32, object: UInt64 = 0) -> ProcessOpenFile { ProcessOpenFile(number, .pipe, canRead: true, canWrite: false, object: object) }
private func tcp(_ number: Int32, _ local: UInt16 = 52_114, _ state: ProcessSocket.State = .connected) -> ProcessOpenFile {
    ProcessOpenFile(number, .socket, socket: ProcessSocket(family: .ipv4, kind: .tcp, state: state, local: .init(host: "10.0.0.5", port: local), remote: .init(host: "17.253.144.10", port: 443)),
                    canRead: true, canWrite: true, object: UInt64(local))
}

/// #3130: the calls. The made-up answers have the numbers of a real one, read from a program that asked about itself.
final class ProcessFileReadingTests: XCTestCase {
    private func put<Value>(_ text: [UInt8], in value: inout Value, at offset: Int = 0) {
        withUnsafeMutableBytes(of: &value) { UnsafeMutableRawBufferPointer(rebasing: $0[offset...]).copyBytes(from: text.prefix($0.count - offset)) }
    }
    private func vnode(_ mode: mode_t = S_IFREG | 0o600, flags: UInt32 = 1, status: UInt32 = 0, path: [UInt8] = Array("/Users/example/a.txt".utf8)) -> vnode_fdinfowithpath {
        var info = vnode_fdinfowithpath()
        (info.pfi.fi_openflags, info.pfi.fi_status, info.pfi.fi_offset) = (flags, status, 5)
        (info.pvip.vip_vi.vi_stat.vst_mode, info.pvip.vip_vi.vi_stat.vst_size, info.pvip.vip_vi.vi_stat.vst_ino) = (mode, 4_096, 77)
        put(path, in: &info.pvip.vip_path)
        return info
    }
    /// 16 bytes each, as they lie there; an IPv4 address in the last four. `ports` as the kernel gives them.
    private func internet(_ kind: Int = SOCKINFO_TCP, vflag: UInt8, near: [UInt8] = [], far: [UInt8] = [], ports: (Int32, Int32) = (0, 0), state: Int32 = 0, so: Int16 = 0) -> socket_fdinfo {
        var info = socket_fdinfo(), ini = in_sockinfo()
        func pad(_ bytes: [UInt8]) -> [UInt8] { [UInt8](repeating: 0, count: 16 - bytes.count) + bytes }
        put(pad(near), in: &ini.insi_laddr)
        put(pad(far), in: &ini.insi_faddr)
        (ini.insi_vflag, ini.insi_lport, ini.insi_fport) = (vflag, ports.0, ports.1)
        (info.psi.soi_kind, info.psi.soi_state, info.psi.soi_so) = (Int32(kind), so, 9)
        info.psi.soi_protocol = kind == SOCKINFO_TCP ? IPPROTO_TCP : IPPROTO_UDP
        if kind == SOCKINFO_TCP {
            (info.psi.soi_proto.pri_tcp.tcpsi_ini, info.psi.soi_proto.pri_tcp.tcpsi_state) = (ini, state)
        } else {
            info.psi.soi_proto.pri_in = ini
        }
        return info
    }
    private func local(_ own: String = "", _ other: String = "", so: Int16 = 0, options: Int16 = 0) -> socket_fdinfo {
        var info = socket_fdinfo(), un = un_sockinfo()
        // The kernel's length is that of the whole address, and the path ends with a 0 before it.
        if !own.isEmpty { put([106, 1] + Array(own.utf8), in: &un.unsi_addr) }
        if !other.isEmpty { put([106, 1] + Array(other.utf8), in: &un.unsi_caddr) }
        (info.psi.soi_kind, info.psi.soi_family, info.psi.soi_state, info.psi.soi_options) = (Int32(SOCKINFO_UN), AF_UNIX, so, options)
        info.psi.soi_proto.pri_un = un
        return info
    }
    private func line(_ info: socket_fdinfo) -> String? { ProcessSocket(info.psi).line }
    private func descriptors(_ kinds: [Int32]) -> [proc_fdinfo] { kinds.enumerated().map { proc_fdinfo(proc_fd: Int32($0), proc_fdtype: UInt32($1)) } }

    func testInternetSockets() {
        // Measured: port 54429 stands there as 0x9dd4.
        XCTAssertEqual(line(internet(vflag: 1, near: [127, 0, 0, 1], ports: (0x9DD4, 0), state: TSI_S_LISTEN)), "TCP 127.0.0.1:54429, listening")
        let near: [UInt8] = [10, 0, 0, 5], far: [UInt8] = [17, 253, 144, 10], ports = (Int32(UInt16(52_114).bigEndian), Int32(UInt16(443).bigEndian))
        XCTAssertEqual(line(internet(vflag: 1, near: near, far: far, ports: ports, state: TSI_S_ESTABLISHED)), "TCP 10.0.0.5:52114 to 17.253.144.10:443, connected")
        XCTAssertEqual(line(internet(vflag: 1)), "TCP, not connected")
        XCTAssertEqual(line(internet(vflag: 2, ports: (ports.1, 0), state: TSI_S_LISTEN)), "TCP *:443, listening")
        XCTAssertEqual(line(internet(vflag: 3, ports: (ports.1, 0), state: TSI_S_LISTEN)), "TCP *:443, listening", "an IPv6 socket that takes IPv4 too")
        let six: [UInt8] = [0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [7]
        let open = ProcessSocket(internet(vflag: 2, near: six, far: six, ports: ports, state: TSI_S_ESTABLISHED).psi)
        XCTAssertEqual(open.line, "TCP [2001:db8::7]:52114 to [2001:db8::7]:443, connected")
        XCTAssertEqual(open.family, .ipv6)
        let mapped = ProcessSocket(internet(vflag: 2, near: [0xFF, 0xFF] + near, far: [0xFF, 0xFF] + far, ports: ports, state: TSI_S__CLOSE_WAIT).psi)
        XCTAssertEqual(mapped.line, "TCP 10.0.0.5:52114 to 17.253.144.10:443, closed by the other side")
        XCTAssertEqual(mapped.family, .ipv4)
        // Measured: fe80::1 on the interface 1.
        XCTAssertEqual(line(internet(SOCKINFO_IN, vflag: 2, near: [0xFE, 0x80, 0, 1] + [UInt8](repeating: 0, count: 11) + [1], ports: (0x2FC9, 0))), "UDP [fe80::1]:51503")
        XCTAssertEqual(line(internet(SOCKINFO_IN, vflag: 1, near: near, far: far, ports: ports, so: Int16(SOI_S_ISCONNECTED))), "UDP 10.0.0.5:52114 to 17.253.144.10:443, connected")
        XCTAssertEqual(line(internet(SOCKINFO_IN, vflag: 1)), "UDP")
        let states = (Int32(-1)...12).map { ProcessSocket.State(tcp: $0) }
        XCTAssertEqual(states, [.notConnected, .notConnected, .listening, .connecting, .connecting, .connected, .closedByTheOther, .closing, .closing, .closing, .closing, .closing, .notConnected, .notConnected])
    }

    func testLocalAndSystemSockets() {
        XCTAssertEqual(line(local("/var/run/example", options: Int16(SO_ACCEPTCONN))), "Local /var/run/example, listening")
        XCTAssertEqual(line(local("", "/var/run/example", so: Int16(SOI_S_ISCONNECTED))), "Local to /var/run/example, connected")
        XCTAssertNil(line(local(so: Int16(SOI_S_ISCONNECTED))), "a pair without a path")
        XCTAssertEqual(line(local("a\n\u{202E}b")), "Local a b, not connected")
        var system = socket_fdinfo()
        system.psi.soi_kind = Int32(SOCKINFO_KERN_CTL)
        put(Array("com.example.control".utf8), in: &system.psi.soi_proto.pri_kern_ctl.kcsi_name)
        XCTAssertEqual(line(system), "macOS com.example.control")
        system.psi.soi_kind = Int32(SOCKINFO_KERN_EVENT)
        XCTAssertNil(line(system))
        var route = socket_fdinfo()
        route.psi.soi_family = 17
        XCTAssertNil(line(route))
        XCTAssertEqual(ProcessSocket(route.psi).family, .other(17))
    }

    func testEachKindOfFile() {
        func found(_ mode: mode_t) -> ProcessOpenFile { ProcessOpenFile(3, vnode(mode)) }
        XCTAssertEqual([S_IFREG, S_IFDIR, S_IFCHR, S_IFBLK, S_IFLNK, S_IFIFO].map { found($0).kind }, [.file, .folder, .device, .device, .file, .pipe])
        XCTAssertEqual(found(S_IFLNK).detail, .link)
        let one = found(S_IFREG), folder = found(S_IFDIR)
        XCTAssertTrue(one.position == 5 && one.size == 4_096 && folder.position == nil && folder.size == nil)
        // Measured: 0x1000b for one opened to read, write and append, 2 for the one that is closed on exec.
        let log = ProcessOpenFile(4, vnode(flags: 0x1000B, status: 2))
        XCTAssertTrue(log.canRead == true && log.canWrite == true && log.isAppending && log.isKeptOnExec == false && one.isKeptOnExec == true)
        func cells(_ file: ProcessOpenFile) -> [String] { ProcessFileColumn.allCases.map { $0.cell(file).text } }
        XCTAssertEqual(cells(log), ["File", "/Users/example/a.txt", "Read, write", "4", StatsFormat.bytes(5), StatsFormat.bytes(4_096), "No"])
        XCTAssertTrue(ProcessFileColumn.access.cell(log).hint != nil && ProcessFileColumn.access.cell(one).hint == nil)
        XCTAssertEqual(ProcessFileColumn.access.cell(ProcessOpenFile(4, vnode(flags: 2))).text, "Write")

        let longest = ProcessOpenFile(3, vnode(path: Array(("/" + String(repeating: "x", count: 1_100)).utf8)))
        XCTAssertTrue(longest.name.count == 1_024 && longest.isPath, "no end in all of its room")
        let odd = ProcessOpenFile(3, vnode(path: Array("/tmp/".utf8) + [0xFF, 65]))
        XCTAssertEqual(odd.name, "/tmp/\u{FFFD}A")
        XCTAssertFalse(odd.isPath, "not the path that the Finder would need")
        XCTAssertEqual(cells(ProcessOpenFile(3, vnode(path: Array("/tmp/a\n\u{202E}b".utf8))))[1], "/tmp/a b")
        let bare = ProcessOpenFile(3, vnode(path: []))
        XCTAssertTrue(!bare.isPath && cells(bare)[1].isEmpty)
        let row = ProcessFileRows(ProcessFileReading([odd, bare, one, folder, found(S_IFCHR)])).rows
        XCTAssertEqual(row.map(\.canOpen), [false, false, true, true, false])
        XCTAssertEqual(row.map(\.isUnnamed), [false, true, false, false, false])
        XCTAssertEqual(row.map { $0.path != nil }, [false, false, true, true, true])
    }

    func testTheOtherKindsAndWhatIsClosedMeanwhile() throws {
        var pipe = pipe_fdinfo(), memory = pshm_fdinfo(), semaphore = psem_fdinfo(), queue = kqueue_fdinfo()
        (pipe.pfi.fi_openflags, memory.pfi.fi_openflags, semaphore.pfi.fi_openflags, queue.pfi.fi_openflags) = (2, 3, 1, 3)
        put(Array("/example.memory".utf8), in: &memory.pshminfo.pshm_name)
        put(Array("/example.lock".utf8), in: &semaphore.pseminfo.psem_name)
        let file = vnode(), socket = local(), kinds = descriptors([1, 2, 6, 3, 4, 5, 7, 9, 10, 11, 0, 42, 1])
        let calls = ProcessFileCalls(now: { 5 }, list: { _ in kinds }, file: { _, number in number == 12 ? .closed : .given(file) }, socket: { _, _ in .given(socket) }, pipe: { [pipe] _, _ in .given(pipe) },
                                     memory: { [memory] _, _ in .given(memory) }, semaphore: { [semaphore] _, _ in .given(semaphore) }, queue: { [queue] _, _ in .given(queue) })
        let reading = try XCTUnwrap(ProcessFileReading.read(7, calls)), rows = ProcessFileRows(reading)
        XCTAssertEqual(reading.files.map(\.number), Array(0...11), "12 was closed between the calls")
        XCTAssertEqual(rows.rows.map { $0.cells.first?.text }, ["File", "Socket", "Pipe", "Shared memory", "Other", "Queue", "Other", "Other", "Other", "Other", "Other", "Other (42)"])
        XCTAssertEqual(rows.rows.filter { !$0.isUnnamed }.map(\.spoken), ["/Users/example/a.txt, File, Read", "/example.memory, Shared memory, Read, write", "/example.lock, Other, Read"])
        XCTAssertEqual(rows.rows.filter(\.isUnnamed).map(\.spoken), ["Socket, None", "Pipe, Write", "Queue, Read, write"] + [String](repeating: "Other", count: 5) + ["Other (42)"])
        XCTAssertTrue(rows.rows.dropFirst(2).allSatisfy { $0.cells.first?.hint != nil || $0.cells.first?.text == "Shared memory" })
        XCTAssertEqual(rows.state.status, "12 open: 1 file, 1 socket, 10 other")
        XCTAssertEqual(rows.state.hint, "File: 1\nSocket: 1\nPipe: 1\nShared memory: 1\nQueue: 1\nOther: 7")
        XCTAssertEqual(ProcessFileReading.read(7, only: [PROX_FDTYPE_SOCKET], calls)?.files.map(\.kind), [.socket])

        let silent = ProcessFileCalls(list: { _ in kinds })
        XCTAssertEqual(ProcessFileReading.read(7, silent)?.files.count, 13, "open, and nothing more is told")
        XCTAssertEqual(ProcessFileColumn.access.cell(ProcessOpenFile(kinds[0])).text, ProcessCellContent.dash)
        XCTAssertTrue(ProcessFileReading.read(7, ProcessFileCalls(list: { _ in nil })) == nil, "refused")
        XCTAssertEqual(ProcessFileReading.read(7, ProcessFileCalls(list: { _ in [] }))?.files, [])
        let gone = [proc_fdinfo](kinds.prefix(1))
        XCTAssertTrue(ProcessFileReading.read(7, ProcessFileCalls(list: { _ in gone }, file: { _, _ in .closed })) == nil, "all of them: it ended")

        let many = descriptors([Int32](repeating: PROX_FDTYPE_PIPE, count: 4_097)), most = try XCTUnwrap(ProcessFileReading.read(7, ProcessFileCalls(list: { _ in many })))
        XCTAssertEqual([most.files.count, most.total], [4_096, 4_097])
        XCTAssertEqual(ProcessFilesState(most).status, "Showing \(4_096.formatted()) of \(4_097.formatted()) open: \(4_096.formatted()) other")
    }

    /// The only row that asks macOS, and only about this process.
    @MainActor func testTheFilesOfThisProcess() throws {
        let path = tempDir().appendingPathComponent("open 3130.txt").path
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data("hello".utf8)))
        var opened = (0..<200).map { _ in open(path, O_RDONLY | O_CLOEXEC) }, ends: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&ends), 0)
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        opened += ends + [listener]
        defer { for one in opened where one >= 0 { close(one) } }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        (address.sin_len, address.sin_family, address.sin_addr.s_addr) = (UInt8(size), sa_family_t(AF_INET), UInt32(INADDR_LOOPBACK).bigEndian)
        let isBound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) == 0 && Darwin.listen(listener, 1) == 0 && Darwin.getsockname(listener, $0, &size) == 0 }
        }
        XCTAssertTrue(isBound)
        let me = try ProcessDetailSource.record(getpid()).get().id, source = ProcessDetailSource.live { _, _ in nil }
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), answer = source.files(me)
        let took = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
        let all = try XCTUnwrap(answer.value)
        print("FILES live: \(all.files.count) open, read in \(took) ms (debug build)")
        func found(_ number: Int32?) -> ProcessOpenFile? { all.files.first { $0.number == number } }
        let text = try XCTUnwrap(found(opened.first))
        XCTAssertTrue(text.kind == .file && text.name.hasSuffix("/open 3130.txt") && text.isPath && text.size == 5 && text.canRead == true && text.canWrite == false && text.isKeptOnExec == false)
        XCTAssertEqual([found(ends.first)?.kind, found(ends.last)?.kind], [.pipe, .pipe])
        XCTAssertEqual([found(ends.first)?.canWrite, found(ends.last)?.canWrite], [false, true])
        XCTAssertEqual(found(listener)?.shownName, "TCP 127.0.0.1:\(UInt16(bigEndian: address.sin_port)), listening")
        XCTAssertEqual(all.total, all.files.count)
        XCTAssertEqual(source.files(ProcessIdentity(pid: getpid(), startSeconds: 1, startMicroseconds: 0)), .not(.ended), "another program with this number")
    }
}

/// #3130: what the plain list has learned: rows without a name, and marks.
@MainActor
final class ProcessPlainListMarkTests: XCTestCase {
    private func row(_ id: String, _ name: String = "x") -> PlainListRow {
        var row = PlainListRow(id: id, cells: [name.isEmpty ? .init(none: "none") : PlainListCell(name)], spoken: id)
        row.isUnnamed = name.isEmpty
        return row
    }
    private func list(_ glow: DetailFake = DetailFake(), canHide: Bool = false, keep: @escaping (PlainListLayout) -> Void = { _ in }) -> PlainList {
        PlainList(name: "things", columns: [PlainListColumn(id: "name", title: "Name", hint: "Its name.", width: 100)], canHideUnnamed: canHide, isMarking: true,
                  keep: keep, highlighting: { _ in try await glow.wait() })
    }
    private func seen(_ list: PlainList) -> [String] { list.visible.map { $0.id + ($0.mark == .new ? "+" : $0.mark == .ended ? "-" : "") } }

    /// #3543
    func testAShorterTimeDoesNotCutTheRoundBeforeIt() async {
        defer { ProcessMarkTime.set(1) }
        let clock = HandClock()
        let list = PlainList(name: "things", columns: [PlainListColumn(id: "name", title: "Name", hint: "Its name.", width: 100)], isMarking: true,
                             highlighting: { if $0 != .seconds(1) { try await clock.wait($0) } })
        ProcessMarkTime.set(5)
        list.show([row("1")], at: 10, longest: 5)
        list.show([row("1"), row("2")], at: 11, longest: 5)
        await eventually("the first waits") { clock.waits == [.seconds(5)] }
        ProcessMarkTime.set(1)
        list.show([row("1"), row("2"), row("3")], at: 12, longest: 5)
        try? await Task.sleep(for: .milliseconds(30))           // the second one is over at once
        XCTAssertEqual(seen(list), ["1", "2+", "3+"], "the first keeps the time it began with")
        clock.go()
        await eventually("both go") { self.seen(list) == ["1", "2", "3"] }
        list.rest()
    }

    func testNewAndGoneRowsShowForAMoment() async {
        let glow = DetailFake(), list = list(glow)
        list.show([row("1"), row("2")], at: 10, longest: 5)
        XCTAssertEqual(seen(list), ["1", "2"], "not at the first reading")
        list.show([row("1"), row("3")], at: 11, longest: 5)
        XCTAssertEqual(seen(list), ["1", "3+", "2-"])
        XCTAssertEqual(list.visible.map(\.saidNow), ["1", "3, new", "2, ended"])
        XCTAssertEqual([list.counts.whole, list.rows.count], [2, 2], "the gone one is not counted")
        list.selection = ["2", "3"]
        list.show([row("1"), row("2"), row("3"), row("4")], at: 12, longest: 5)
        XCTAssertEqual(seen(list), ["1", "2", "3+", "4+"], "one that was left out once is not new")
        await eventually("both wait") { glow.waits == 2 }
        glow.go()
        glow.go()
        await eventually("their second is over") { self.seen(list) == ["1", "2", "3", "4"] }
        list.show([row("1")], at: 13, longest: 5)
        XCTAssertEqual(seen(list), ["1", "2-", "3-", "4-"])
        list.show([row("1"), row("9")], at: 30, longest: 5)
        XCTAssertEqual(seen(list), ["1", "9"], "after a gap")
        list.show([row("1"), row("5")], at: 31, longest: 5, off: [.new])
        XCTAssertEqual(seen(list), ["1", "5", "9-"])
        list.rest()
        XCTAssertEqual(seen(list), ["1", "5"])
        list.show([row("7")], at: 32, longest: 5)
        XCTAssertEqual(seen(list), ["7"], "after a rest")
        list.show([], at: 33, longest: 5, off: [.ended])
        XCTAssertEqual(seen(list), [])
        list.rest()
    }

    func testWhatHappensDuringAReadingWins() async {
        let glow = DetailFake(), list = list(glow)
        func made(_ rows: [PlainListRow], _ past: PlainListPast, at time: Double) -> PlainListMade { past.made(rows, at: time, longest: 5, off: []) }
        list.show([row("1", "a"), row("2", "b")], at: 1)
        var next = made([row("1", "a"), row("3", "b")], list.past(), at: 2)
        list.filter = "b"
        list.take(next)
        XCTAssertEqual(seen(list), ["3+", "2-"], "the filter came later")
        XCTAssertEqual(list.count, "1 of 2")
        list.filter = ""
        next = made([row("1", "a"), row("3", "b"), row("4", "c")], list.past(), at: 3)
        await eventually("it waits") { glow.waits == 1 }
        glow.go()
        await eventually("over") { self.seen(list) == ["1", "3"] }
        list.take(next)
        XCTAssertEqual(seen(list), ["1", "3", "4+"], "a mark does not come back")
        next = made([row("1", "a")], list.past(), at: 4)
        list.rest()
        list.take(next)
        XCTAssertEqual(seen(list), ["1"], "covered meanwhile")
        next = made([row("1", "a")], list.past(), at: 5)
        XCTAssertTrue(next.isSame)
        list.click("name")
        list.take(next)
        XCTAssertEqual(seen(list), ["1"])
        list.empty()
        XCTAssertTrue(list.visible.isEmpty && list.rows.isEmpty && list.counts == PlainListCounts())
    }

    func testRowsWithoutANameAreHidden() {
        var kept: [PlainListLayout] = []
        let list = list(canHide: true) { kept.append($0) }
        list.show([row("1", "apple"), row("2", ""), row("3", "pear"), row("4", "")])
        XCTAssertEqual(seen(list), ["1", "3"])
        XCTAssertEqual(list.counts, PlainListCounts(whole: 2, fits: 2, unnamed: 2))
        list.filter = "pear"
        XCTAssertEqual([seen(list).joined(), list.count], ["3", "1 of 2"], "the hidden ones are not in the count")
        let menu = PlainListView.options(list), item = menu.items.first as? ProcessMenuItem
        XCTAssertTrue(menu.items.map(\.title) == ["Hide Those Without a Name"] && item?.state == .on && item?.toolTip != nil)
        item?.press()
        XCTAssertEqual([seen(list).joined(), list.count], ["3", "1 of 4"])
        list.filter = ""
        XCTAssertEqual(seen(list), ["1", "2", "3", "4"])
        XCTAssertEqual(PlainListView.options(list).items.first?.state, .off)
        XCTAssertEqual(kept.last.map { PlainListLayout(stored: $0.kept) }, list.layout)
        XCTAssertTrue(kept.last?.showsUnnamed == true && !PlainListLayout(stored: ["showsUnnamed": "x"]).showsUnnamed)
        list.turnUnnamed()
        list.show([row("1", "apple"), row("5", "")])
        XCTAssertEqual(seen(list), ["1", "3-"], "a hidden one comes and goes unseen")
        list.rest()

        let other = self.list()
        other.show([row("1", "")])
        other.turnUnnamed()
        XCTAssertTrue(seen(other) == ["1"] && !other.layout.showsUnnamed, "a page that hides nothing")
    }
}

/// #3130: the page in its window. None is shown, no real process is read.
@MainActor
final class ProcessFilesPageTests: XCTestCase {
    final class Answers<Reading: Sendable & Equatable>: @unchecked Sendable {
        private let lock = NSLock()
        private var _answer: ProcessDetailAnswer<Reading>, _held = false, _reads = 0
        init(_ first: Reading) { _answer = .given(first) }
        var answer: ProcessDetailAnswer<Reading> { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        func read() -> ProcessDetailAnswer<Reading> {
            lock.withLock { _reads += 1 }
            while held { usleep(1_000) }
            return answer
        }
    }

    @MainActor final class Rig {
        /// Each its own: one program has one reading at a time in the whole app.
        private static var number: Int32 = 7_000
        let windows = ProcessDetailWindows(), fake = DetailFake(), glow = DetailFake(), files = Answers(ProcessFileReading()), threads = Answers(ProcessThreadReading()), sockets = Answers(ProcessFileReading())
        let row: ProcessRow
        var covered = false, page = ProcessPage.files, off: Set<ProcessRowKind> = [], kept: [String: PlainListLayout] = [:], revealed: [URL] = []
        /// #3135
        var clock: Date?, services = ProcessServices { nil }
        /// #3302
        var helper = ProcessHelperPages(.none)
        /// #3131: another page gives its own answers.
        var answers: ((inout ProcessDetailSource) -> Void)?, layouts: [String: PlainListLayout] = [:]
        init() {
            Self.number += 1
            row = ProcessRow(id: ProcessIdentity(pid: Self.number, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: geteuid(), user: "example", state: .running, nice: 0,
                             name: "browser", path: "/opt/example/browser", numbers: nil, rates: nil, age: 100)
            fake.look = .there(row, parent: nil)
            windows.present = { _ in }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { _ in }
            windows.isCovered = { [unowned self] _ in covered }
            windows.makeModel = { [unowned self] row, reading in
                let fake = fake, glow = glow, files = files, threads = threads, sockets = sockets
                var source = fake.source
                source.files = { _ in files.read() }
                source.threads = { _ in threads.read() }
                source.sockets = { _ in sockets.read() }
                source.services = services
                answers?(&source)
                let model = ProcessDetailModel(row: row, reading: reading, source: source, helper: helper, icon: { _, _ in nil },
                                               signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }), page: page,
                                               list: { layouts[$0] ?? PlainListLayout() }, keepList: { [weak self] in self?.kept[$0] = $1 }, coloursOff: { [weak self] in self?.off ?? [] }, now: { [weak self] in self?.clock ?? Date() },
                                               pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) }, highlighting: { _ in try await glow.wait() })
                model.actions.reveal = { [weak self] in self?.revealed.append($0) }
                return model
            }
            windows.extLive = true
        }
        func done() {
            (fake.held, files.held, threads.held, sockets.held) = (false, false, false, false)
            windows.extLive = false
        }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    static func settle(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    static func opened(_ r: Rig, _ files: [ProcessOpenFile] = []) async throws -> (ProcessDetailModel, NSWindow) {
        r.files.answer = .given(ProcessFileReading(files))
        XCTAssertTrue(r.windows.open(r.row) == nil)
        let model = try XCTUnwrap(r.windows.model(r.row.id)), window = try XCTUnwrap(r.windows.window(r.row.id))
        await eventually("it waits") { r.fake.waits >= 1 && !model.isAskingFiles && !model.isAskingThreads && !model.isAskingConnections && model.libraryReader.isIdle && model.memoryReader.isIdle && model.environmentReader.isIdle && model.rightsReader.isIdle }
        return (model, window)
    }
    /// The window's next reading.
    static func next(_ r: Rig, _ model: ProcessDetailModel, _ files: [ProcessOpenFile], at time: Double) async {
        r.files.answer = .given(ProcessFileReading(files, time: time))
        await next(r, model)
    }
    static func next(_ r: Rig, _ model: ProcessDetailModel) async {
        let waits = r.fake.waits
        r.fake.go()
        await eventually("the next reading") { (r.fake.waits == waits + 1 || model.ended != nil) && !model.isAskingFiles && !model.isAskingThreads && !model.isAskingConnections && model.libraryReader.isIdle && model.memoryReader.isIdle && model.environmentReader.isIdle && model.rightsReader.isIdle }
    }
    private func cover(_ r: Rig, _ window: NSWindow, _ isCovered: Bool) {
        r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    private func seen(_ list: PlainList) -> [String] { list.visible.map { ($0.cells.dropFirst().first?.text ?? "") + ($0.mark == .new ? "+" : $0.mark == .ended ? "-" : "") } }

    func testItReadsOnlyWhileItIsOnScreen() async throws {
        let r = rig()
        r.page = .general
        let (model, window) = try await Self.opened(r, [file(3, "/a")])
        await Self.next(r, model)
        XCTAssertEqual(r.files.reads, 0, "another page")
        model.turn(to: .files)
        await eventually("at once") { model.live.files.status == "1 open: 1 file" }
        await Self.next(r, model, [file(3, "/a"), file(4, "/b")], at: 1)
        XCTAssertEqual(seen(model.files), ["/a", "/b+"])
        var reads = r.files.reads
        model.turn(to: .threads)
        XCTAssertEqual(seen(model.files), ["/a", "/b"], "no mark waits on another page")
        await Self.next(r, model)
        XCTAssertEqual(r.files.reads, reads)
        r.files.answer = .given(ProcessFileReading([file(5, "/c")], time: 2))
        model.turn(to: .files)
        await eventually("back") { r.files.reads == reads + 1 && !model.isAskingFiles }
        XCTAssertEqual(seen(model.files), ["/c"], "nothing is marked after a gap")
        reads = r.files.reads
        cover(r, window, true)
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.files.reads, reads, "covered")
        r.files.answer = .given(ProcessFileReading([file(6, "/d")], time: 3))
        cover(r, window, false)
        await eventually("seen again") { r.files.reads > reads && !model.isAskingFiles }   // or twice: the `go` from while it was covered is still there
        XCTAssertEqual(seen(model.files), ["/d"])
        window.close()
        reads = r.files.reads
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.files.reads, reads, "closed")
    }

    func testClosedDuringAReading() async throws {
        let r = rig()
        r.files.held = true
        XCTAssertTrue(r.windows.open(r.row) == nil)
        await eventually("it reads") { r.files.reads == 1 }
        weak var model = r.windows.model(r.row.id)
        XCTAssertEqual(model?.live.files.instead, "Reading the open files\u{2026}")
        r.windows.window(r.row.id)?.close()
        await eventually("no model is left, though the call has not come back") { model == nil }
    }

    /// A file on a network disk that is gone.
    func testACallThatDoesNotComeBack() async throws {
        let r = rig(), other = rig()
        r.files.held = true
        XCTAssertTrue(r.windows.open(r.row) == nil)
        var model = try XCTUnwrap(r.windows.model(r.row.id))
        await eventually("it reads") { r.files.reads == 1 }
        for n in 2...4 {
            r.fake.go()
            await eventually("the window reads on") { r.fake.waits >= n }
        }
        XCTAssertEqual(r.files.reads, 1, "not asked again")
        model.turn(to: .threads)
        await eventually("another page") { r.threads.reads >= 1 && !model.isAskingThreads }
        model.turn(to: .general)
        await eventually("and the folder on it") { r.fake.count("folder") >= 1 }
        for _ in 0..<3 {
            r.windows.window(r.row.id)?.close()
            r.page = .files
            XCTAssertTrue(r.windows.open(r.row) == nil)
        }
        model = try XCTUnwrap(r.windows.model(r.row.id))
        await eventually("asked and turned away") { !model.isAskingFiles }
        XCTAssertEqual(r.files.reads, 1, "one thread for a program, however often it is opened")
        XCTAssertEqual(model.live.files.instead, "Reading the open files\u{2026}")
        let (second, _) = try await Self.opened(other, [file(3, "/a")])
        XCTAssertEqual(second.live.files.status, "1 open: 1 file", "another window")
        r.files.answer = .given(ProcessFileReading([file(9, "/late")]))
        r.files.held = false
        await eventually("it comes back") {
            r.fake.go()
            return model.live.files.status == "1 open: 1 file"
        }
    }

    func testRefusedNoneAndEnded() async throws {
        let r = rig(), (model, _) = try await Self.opened(r)
        XCTAssertEqual([model.live.files.instead, model.live.files.status], ["There are no open files to display.", ""])
        r.files.answer = .not(.belongsTo("root"))
        await Self.next(r, model)
        XCTAssertEqual(model.live.files.instead, "Not told: it belongs to root")
        await Self.next(r, model, [file(3, "/a")], at: 1)
        XCTAssertEqual(seen(model.files), ["/a"])
        r.files.answer = .not(.ended)
        await Self.next(r, model)
        r.fake.look = .ended
        await Self.next(r, model)
        XCTAssertTrue(model.ended != nil && model.live.files.instead == nil)
        XCTAssertEqual(seen(model.files), ["/a"], "the last list stays")

        let late = rig()
        late.page = .general
        let (gone, _) = try await Self.opened(late)
        late.fake.look = .ended
        await Self.next(late, gone)
        gone.turn(to: .files)
        XCTAssertEqual(gone.live.files.instead, "Not known: it ended before this was read")
    }

    private func key(_ text: String, code: UInt16, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testTheRowsTheirMenuAndTheFinder() async throws {
        let folder = tempDir(), there = folder.appendingPathComponent("a.txt").path
        XCTAssertTrue(FileManager.default.createFile(atPath: there, contents: nil))
        let r = rig(), all = [tcp(8), pipe(9), file(4, "/gone/b.txt"), file(3, there), file(5, folder.path, .folder), file(6, "/dev/null", .device), pipe(7)]
        let (model, window) = try await Self.opened(r, all)
        await Self.settle(window)
        let table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController), list = model.files
        XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Kind \u{2191}", "Name", "Access", "Number"])
        XCTAssertEqual(list.visible.map(\.id), [all[2], all[3], all[4], all[0], all[5]].map(\.id), "kind, then name")
        XCTAssertEqual(list.counts.unnamed, 2)
        XCTAssertEqual(model.live.files.status, "7 open: 3 files, 1 socket, 3 other")
        func cell(_ column: Int) -> PlainListCellView? { table.view(atColumn: column, row: 0, makeIfNecessary: true) as? PlainListCellView }
        XCTAssertEqual([cell(0)?.label.lineBreakMode, cell(1)?.label.lineBreakMode], [.byTruncatingTail, .byTruncatingMiddle])

        func menu(_ row: Int) -> [String: ProcessMenuItem] {
            let menu = controller.menu(row: row, column: 0)
            XCTAssertEqual(menu.items.map(\.title), ["Show in Finder", "Copy Path", "", "Copy", "Copy \"Kind\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
            return Dictionary(menu.items.compactMap { $0 as? ProcessMenuItem }.map { ($0.title, $0) }, uniquingKeysWith: { a, _ in a })
        }
        XCTAssertEqual((0..<5).map { menu($0)["Show in Finder"]?.isEnabled }, [true, true, true, false, false])
        XCTAssertEqual((0..<5).map { menu($0)["Copy Path"]?.isEnabled }, [true, true, true, false, true])
        menu(1)["Show in Finder"]?.press()
        await eventually("shown") { r.revealed.map(\.path) == [there] }
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([2], byExtendingSelection: false)
        table.keyDown(with: try key("\r", code: 36))
        await eventually("Return, a folder") { r.revealed.count == 2 }
        XCTAssertTrue(r.revealed.last?.hasDirectoryPath == true)
        table.selectRowIndexes([3], byExtendingSelection: false)
        table.keyDown(with: try key("\r", code: 36))
        model.showInFinder(list.visible[3])
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key("\r", code: 76))
        await eventually("one that is gone") { model.actions.notes.map(\.text) == ["b.txt is no longer there"] }
        XCTAssertEqual(r.revealed.count, 2, "not the socket, not the file that is gone")
        XCTAssertTrue(table.doubleAction != nil && table.target === controller)

        defer { Pasteboard.general.clearContents() }
        menu(1)["Copy Path"]?.press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), there)
        table.selectRowIndexes([0, 1, 3], byExtendingSelection: false)
        let several = controller.menu(row: 0, column: -1).items.compactMap { $0 as? ProcessMenuItem }
        XCTAssertEqual(several.prefix(2).map(\.title), ["Show in Finder", "Copy Paths"])
        XCTAssertEqual(several.first?.isEnabled, false)
        several.dropFirst().first?.press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "/gone/b.txt\n" + there)

        list.filter = "17.253 tcp"
        XCTAssertEqual(list.visible.map(\.id), [all[0].id])
        XCTAssertTrue(window.makeFirstResponder(nil))
        window.sendEvent(try key("\u{1B}", code: 53))
        XCTAssertEqual(list.filter, "", "Escape empties the filter")
        list.turnUnnamed()
        XCTAssertEqual(list.visible.count, 7)
        XCTAssertTrue(r.kept["files"]?.showsUnnamed == true && r.kept["threads"] == nil)
    }

    func testMarksInBothListsAndANewTheme() async throws {
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        let r = rig(), (model, window) = try await Self.opened(r, [file(3, "/a", object: 1), file(4, "/b", object: 2)])
        // The number 4 is another file now.
        await Self.next(r, model, [file(3, "/a", object: 1), file(4, "/c", object: 3)], at: 1)
        await Self.settle(window)
        XCTAssertEqual(seen(model.files), ["/a", "/b-", "/c+"])
        var table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        func kinds() -> [ProcessRowKind?] { (0..<table.numberOfRows).map { (table.rowView(atRow: $0, makeIfNecessary: true) as? ProcessRowView)?.kind } }
        XCTAssertEqual(kinds(), [nil, .ended, .new])
        for name in ["daylight", nil] {
            ThemeRuntime.palette = name == nil ? palette : try ProcessThreadsPageTests.theme("daylight")
            controller.look(at: name == nil ? -8 : -7)
            let cell = try XCTUnwrap(table.view(atColumn: 1, row: 2, makeIfNecessary: true) as? PlainListCellView)
            XCTAssertEqual(cell.label.textColor, ProcessRowPaint.all()[.new]?.text)
            XCTAssertEqual(kinds(), [nil, .ended, .new])
        }
        await eventually("one wait") { r.glow.waits == 1 }
        r.glow.go()
        await eventually("over") { self.seen(model.files) == ["/a", "/c"] }
        await Self.settle(window)
        XCTAssertEqual(kinds(), [nil, nil])
        r.off = [.new, .ended]
        await Self.next(r, model, [file(5, "/d")], at: 2)
        XCTAssertEqual(seen(model.files), ["/d"], "row colours are off")

        r.off = []
        func threads(_ ids: [UInt64], at time: Double) { r.threads.answer = .given(ProcessThreadReading(ids.map { ProcessThread(id: $0) }, time: time)) }
        threads([1, 2], at: 3)
        model.turn(to: .threads)
        await eventually("the threads") { model.threads.visible.count == 2 && !model.isAskingThreads }
        threads([1, 3], at: 4)
        await Self.next(r, model)
        XCTAssertEqual(model.threads.visible.map(\.mark), [nil, .new, .ended])
        XCTAssertEqual(model.live.threads.status, "2 threads, 0 running")
        await Self.settle(window)
        table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first)
        controller = try XCTUnwrap(table.delegate as? PlainListController)
        XCTAssertEqual(kinds(), [.waiting, .new, .ended])
        XCTAssertEqual(controller.menu(row: 0, column: -1).items.prefix(3).map(\.title), ["Stack\u{2026}", "", "Copy"], "threads have no file")
    }

    /// Nothing here asks the table for a row: that would make one that the page does not show.
    func testRowsThatComeLaterCanBeSeen() async throws {
        let r = rig(), (model, window) = try await Self.opened(r)
        await Self.settle(window)
        let table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first)
        for (time, count) in [3, 8, 8, 2, 0, 5].enumerated() {
            r.off = [.new, .ended]
            await Self.next(r, model, (0..<count).map { file(Int32($0), "/\($0)", object: UInt64($0) + 1) }, at: Double(time + 1))
            await Self.settle(window)
            var seen: [String] = []
            table.enumerateAvailableRowViews { row, n in
                if !row.isHidden, row.alphaValue == 1, n < table.numberOfRows { seen.append((row.view(atColumn: 1) as? PlainListCellView)?.label.stringValue ?? "-") }
            }
            XCTAssertEqual(seen.sorted(), (0..<count).map { "/\($0)" }, "reading \(time + 1)")
            XCTAssertEqual(table.numberOfRows, count)
        }
    }

    func testNothingIsCutButLongPaths() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let r = rig(), long = file(1_023, "/Users/example/Library/Caches/com.example.browser/" + String(repeating: "deep/", count: 30) + "the-end.txt", write: true)
            let (model, window) = try await Self.opened(r, [ProcessOpenFile(1_000, .sharedMemory, name: "/example.memory", canRead: true, canWrite: true), long] + (0..<60).map { tcp(1_024 + $0) })
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            for smallest in [false, true] {
                if smallest { window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size)) }
                await Self.settle(window)
                let table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
                XCTAssertGreaterThan(clip.bounds.height, sz(200))
                XCTAssertEqual(table.numberOfRows, 62)
                for (row, column) in [0, 1, 61].flatMap({ row in (0..<table.numberOfColumns).map { (row, $0) } }) {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView)
                    cell.layoutSubtreeIfNeeded()
                    if row == 0, column == 1 {
                        XCTAssertGreaterThan(cell.label.intrinsicContentSize.width, cell.label.frame.width, "this one is cut, in the middle")
                    } else {
                        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width + 1, cell.label.frame.width, "\(cell.label.stringValue) at \(size)")
                    }
                }
            }
            for column in ProcessFileColumn.all {
                XCTAssertLessThanOrEqual(ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width, sz(column.width) - sz(12), "\(column.title) with its arrow at \(size)")
            }
            r.done()
        }
    }

    /// Printed: 1,000 open files, of which each reading brings and takes a few.
    func testTheCostOfAThousandFiles() async throws {
        let r = rig(), (model, window) = try await Self.opened(r)
        await Self.settle(window)
        let table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController), list = model.files
        var made: [Double] = [], shown: [Double] = []
        func timed(_ run: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            run()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }
        for n in 0..<21 {
            let reading = ProcessFileReading((0..<1_000).map { file(Int32($0), "/Users/example/Library/Caches/com.example.browser/file \($0 + ($0 % 200 == 0 ? n : 0))", object: UInt64($0 % 200 == 0 ? $0 + n * 10_000 : $0)) }, time: Double(n))
            var past: PlainListPast?, new: PlainListMade?
            let before = timed { past = list.past() }
            made.append(timed { new = past?.made(ProcessFileRows(reading).rows, at: reading.time, longest: 5, off: []) })
            shown.append(before + timed { if let new { list.take(new) }; controller.update() })
            if n == 0 { list.selection = [try XCTUnwrap(list.visible.last).id] }
        }
        let onMain = ProcessStatisticLine.median(shown.dropFirst().map { $0 }) ?? 0
        print("FILES 1000: made in \(ProcessStatisticLine.median(made) ?? 0) ms beside the main thread, shown in \(onMain) ms on it (medians, debug build)")
        XCTAssertEqual(list.rows.count, 1_000)
        XCTAssertLessThan(onMain, 25, "the aim is 2; a busy machine is slower")
        let cells = controller.changedCells, edition = list.visible
        list.show(list.rows, at: 21)
        list.rest()
        controller.update()
        let quiet = controller.changedCells
        list.show(list.rows, at: 22)
        list.show(list.rows, at: 23)
        controller.update()
        XCTAssertEqual(controller.changedCells, quiet, "nothing changed, nothing is made again")
        XCTAssertTrue(cells <= quiet && edition.count >= 1_000)
    }
}
