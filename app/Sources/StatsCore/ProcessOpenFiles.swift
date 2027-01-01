// #3130: what one program has open. PROC_PIDLISTFDS gives the numbers and their kinds, proc_pidfdinfo tells of each. Only
// calls and kinds of the public header sys/proc_info.h. A file on a disk that does not answer can hold a call for good.

import Darwin
import Foundation

/// Ports are in the Mac's own byte order here.
public struct ProcessSocket: Sendable, Equatable {
    public enum Family: Sendable, Equatable { case ipv4, ipv6, local, system, other(Int32) }
    public enum Kind: Sendable, Equatable { case tcp, udp, other(Int32) }
    public enum State: Sendable, Equatable { case listening, connecting, connected, closedByTheOther, closing, notConnected }
    public struct Address: Sendable, Equatable {
        /// Digits, never a name: nobody is asked for one.
        public var host: String, port: UInt16
        /// Every address of this Mac.
        public var isAny: Bool
        /// #3135: of a link-local address, the interface it is on: the same address can be on each.
        public var zone: String
        public init(host: String, port: UInt16, isAny: Bool = false, zone: String = "") { (self.host, self.port, self.isAny, self.zone) = (host, port, isAny, zone) }
    }
    /// #3135: exactly, in the words of the kernel (TSI_S_).
    public enum TCP: Sendable, Hashable {
        case listen, synSent, synReceived, established, finWait1, finWait2, closeWait, closing, lastACK, timeWait, closed, other(Int32)
    }
    /// What it talks now: IPv4 also for an IPv6 socket that has an IPv4 address.
    public var family: Family, kind: Kind, state: State
    /// nil: neither an address nor a port yet.
    public var local: Address?, remote: Address?
    /// Of a local socket: its own path and the one it is connected to. Of a system socket: the name of the control.
    public var path = "", remotePath = ""
    /// #3135: nil: it is not TCP, or macOS does not tell.
    public var tcp: TCP?
    /// Another one for each socket, also when the kernel puts a new one where an old one was.
    public var generation: UInt64 = 0
    /// #3678: the kernel's id of a TCP connection, inp_gencnt: the one number that the open files and the list of all have alike. 0: not told.
    public var connectionID: UInt64 = 0

    public init(family: Family, kind: Kind = .other(0), state: State = .notConnected, local: Address? = nil, remote: Address? = nil, path: String = "", remotePath: String = "") {
        (self.family, self.kind, self.state, self.local, self.remote, self.path, self.remotePath) = (family, kind, state, local, remote, path, remotePath)
    }

    init(_ info: socket_info) {
        self.init(family: .other(info.soi_family), kind: .other(info.soi_protocol), state: State(info))
        switch Int(info.soi_kind) {
        case SOCKINFO_TCP:
            take(info.soi_proto.pri_tcp.tcpsi_ini)
            kind = .tcp
            state = State(tcp: info.soi_proto.pri_tcp.tcpsi_state)
            tcp = TCP(info.soi_proto.pri_tcp.tcpsi_state)
        case SOCKINFO_IN:
            take(info.soi_proto.pri_in)
            if info.soi_protocol == IPPROTO_UDP { kind = .udp } else if info.soi_protocol == IPPROTO_TCP { kind = .tcp }
        case SOCKINFO_UN:
            family = .local
            (path, remotePath) = (Self.path(info.soi_proto.pri_un.unsi_addr), Self.path(info.soi_proto.pri_un.unsi_caddr))
        case SOCKINFO_KERN_CTL:
            family = .system
            path = withUnsafeBytes(of: info.soi_proto.pri_kern_ctl.kcsi_name) { ProcessOpenFile.text($0).text }
        case SOCKINFO_KERN_EVENT: family = .system
        default: break
        }
    }

    private mutating func take(_ info: in_sockinfo) {
        // Both bits: an IPv6 socket that takes IPv4 too.
        let isIPv4 = info.insi_vflag & UInt8(INI_IPV4) != 0 && info.insi_vflag & UInt8(INI_IPV6) == 0
        // The other end tells what an open connection talks.
        func address(_ six: in6_addr, _ port: Int32) -> (Address?, isFour: Bool) {
            let found = Self.host(six, isIPv4: isIPv4), port = UInt16(bigEndian: UInt16(truncatingIfNeeded: port))
            return (found.isAny && port == 0 ? nil : Address(host: found.text, port: port, isAny: found.isAny, zone: found.zone), found.isFour)
        }
        let (near, isNearFour) = address(info.insi_laddr.ina_6, info.insi_lport), (far, isFarFour) = address(info.insi_faddr.ina_6, info.insi_fport)
        (local, remote, generation, connectionID) = (near, far, info.insi_gencnt, info.insi_gencnt)
        family = isNearFour || isFarFour ? .ipv4 : .ipv6
    }

    /// An IPv4 address stands in the last four bytes, alone or after ::ffff: .
    static func host(_ address: in6_addr, isIPv4: Bool) -> (text: String, isAny: Bool, isFour: Bool, zone: String) {
        var bytes = withUnsafeBytes(of: address) { Array($0) }, zone = ""
        let isFour = isIPv4 || (bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF)
        if isFour {
            bytes = Array(bytes.suffix(4))
        } else if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
            // The kernel keeps the number of the interface inside a link-local address (measured: fe80:1::1).
            zone = interface(UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
            (bytes[2], bytes[3]) = (0, 0)
        }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(isFour ? AF_INET : AF_INET6, &bytes, &text, socklen_t(text.count))
        return (String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self), bytes.allSatisfy { $0 == 0 }, isFour, zone)
    }

    /// Its name (en0), or the number when it is gone.
    private static func interface(_ number: UInt32) -> String {
        guard number != 0 else { return "" }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(number, &name) != nil else { return String(number) }
        return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// A length, the family, then the path, with or without a 0 after it.
    private static func path<Value>(_ address: Value) -> String {
        withUnsafeBytes(of: address) { bytes in
            let length = min(Int(bytes.first ?? 0), bytes.count)
            return length > 2 ? ProcessOpenFile.text(UnsafeRawBufferPointer(rebasing: bytes[2..<length])).text : ""
        }
    }
}

extension ProcessSocket.State {
    init(tcp state: Int32) {
        self = switch state {
        case TSI_S_LISTEN: .listening
        case TSI_S_SYN_SENT, TSI_S_SYN_RECEIVED: .connecting
        case TSI_S_ESTABLISHED: .connected
        case TSI_S__CLOSE_WAIT: .closedByTheOther
        case TSI_S_FIN_WAIT_1, TSI_S_CLOSING, TSI_S_LAST_ACK, TSI_S_FIN_WAIT_2, TSI_S_TIME_WAIT: .closing
        default: .notConnected
        }
    }
    init(_ info: socket_info) {
        let state = Int32(info.soi_state)
        self = if Int32(info.soi_options) & SO_ACCEPTCONN != 0 { .listening }
            else if state & SOI_S_ISCONNECTED != 0 { .connected }
            else if state & SOI_S_ISCONNECTING != 0 { .connecting }
            else if state & SOI_S_ISDISCONNECTING != 0 { .closing }
            else { .notConnected }
    }
}

extension ProcessSocket.TCP {
    init(_ state: Int32) {
        self = switch state {
        case TSI_S_CLOSED: .closed
        case TSI_S_LISTEN: .listen
        case TSI_S_SYN_SENT: .synSent
        case TSI_S_SYN_RECEIVED: .synReceived
        case TSI_S_ESTABLISHED: .established
        case TSI_S__CLOSE_WAIT: .closeWait
        case TSI_S_FIN_WAIT_1: .finWait1
        case TSI_S_CLOSING: .closing
        case TSI_S_LAST_ACK: .lastACK
        case TSI_S_FIN_WAIT_2: .finWait2
        case TSI_S_TIME_WAIT: .timeWait
        default: .other(state)
        }
    }
}

public struct ProcessOpenFile: Sendable, Equatable, Identifiable {
    /// In the order of the page.
    public enum Kind: Int, Sendable, CaseIterable { case file, folder, socket, pipe, sharedMemory, device, queue, other }
    /// What the kind alone does not say.
    public enum Detail: Sendable, Equatable { case link, semaphore, fileEvents, networkPolicy, channel, nexus, appleTalk, unknown(UInt32) }

    /// The number the program uses for it.
    public var number: Int32
    public var kind: Kind, detail: Detail?
    /// The path of what is on a disk, the name of shared memory or a semaphore; else empty.
    public var name = ""
    /// It is a path, and every byte of it is in `name`.
    public var isPath = false
    public var socket: ProcessSocket?
    /// nil: not told.
    public var canRead: Bool?, canWrite: Bool?, isKeptOnExec: Bool?
    public var isAppending = false
    public var position: Int64?, size: Int64?
    /// What stands behind the number. The same number with another one is another row.
    var object: UInt64 = 0, disk: UInt32 = 0
    public var id: String { "\(number) \(kind.rawValue) \(disk) \(object)" }

    public init(_ number: Int32, _ kind: Kind, detail: Detail? = nil, name: String = "", isPath: Bool = false, socket: ProcessSocket? = nil,
                canRead: Bool? = nil, canWrite: Bool? = nil, object: UInt64 = 0) {
        (self.number, self.kind, self.detail, self.name, self.isPath, self.socket) = (number, kind, detail, name, isPath, socket)
        (self.canRead, self.canWrite, self.object) = (canRead, canWrite, object)
    }

    /// Up to its end, or all of it. `isWhole`: nothing in it had to be replaced.
    static func text(_ bytes: UnsafeRawBufferPointer) -> (text: String, isWhole: Bool) {
        let part = bytes.prefix { $0 != 0 }
        return String(bytes: part, encoding: .utf8).map { ($0, true) } ?? (String(decoding: part, as: UTF8.self), false)
    }

    private mutating func take(_ info: proc_fileinfo) {
        let flags = Int32(truncatingIfNeeded: info.fi_openflags)
        (canRead, canWrite) = (flags & FREAD != 0, flags & FWRITE != 0)
        isAppending = flags & O_APPEND != 0
        isKeptOnExec = Int32(truncatingIfNeeded: info.fi_status) & PROC_FP_CLEXEC == 0
        position = info.fi_offset
    }

    init(_ number: Int32, _ info: vnode_fdinfowithpath) {
        let found = info.pvip.vip_vi.vi_stat
        let (kind, detail): (Kind, Detail?) = switch found.vst_mode & S_IFMT {
        case S_IFDIR: (.folder, nil)
        case S_IFCHR, S_IFBLK: (.device, nil)
        case S_IFIFO: (.pipe, nil)
        case S_IFLNK: (.file, .link)
        default: (.file, nil)
        }
        self.init(number, kind, detail: detail)
        take(info.pfi)
        (object, disk) = (found.vst_ino, found.vst_dev)
        (name, isPath) = withUnsafeBytes(of: info.pvip.vip_path) { Self.text($0) }
        if name.isEmpty { isPath = false }
        if kind == .file { size = found.vst_size } else { position = nil }
    }
    init(_ number: Int32, _ info: socket_fdinfo) {
        self.init(number, .socket, socket: ProcessSocket(info.psi), object: info.psi.soi_so)
        take(info.pfi)
        position = nil
    }
    init(_ number: Int32, _ info: pipe_fdinfo) {
        self.init(number, .pipe, object: info.pipeinfo.pipe_handle)
        take(info.pfi)
        position = nil
    }
    init(_ number: Int32, _ info: pshm_fdinfo) {
        self.init(number, .sharedMemory, name: withUnsafeBytes(of: info.pshminfo.pshm_name) { Self.text($0).text })
        take(info.pfi)
        (position, size) = (nil, info.pshminfo.pshm_stat.vst_size)
    }
    init(_ number: Int32, _ info: psem_fdinfo) {
        self.init(number, .other, detail: .semaphore, name: withUnsafeBytes(of: info.pseminfo.psem_name) { Self.text($0).text })
        take(info.pfi)
        position = nil
    }
    init(_ number: Int32, _ info: kqueue_fdinfo) {
        self.init(number, .queue)
        take(info.pfi)
        position = nil
    }
    /// Only its kind is known.
    init(_ info: proc_fdinfo) {
        let (kind, detail): (Kind, Detail?) = switch Int32(truncatingIfNeeded: info.proc_fdtype) {
        case PROX_FDTYPE_VNODE: (.file, nil)
        case PROX_FDTYPE_SOCKET: (.socket, nil)
        case PROX_FDTYPE_PSHM: (.sharedMemory, nil)
        case PROX_FDTYPE_PSEM: (.other, .semaphore)
        case PROX_FDTYPE_KQUEUE: (.queue, nil)
        case PROX_FDTYPE_PIPE: (.pipe, nil)
        case PROX_FDTYPE_FSEVENTS: (.other, .fileEvents)
        case PROX_FDTYPE_NETPOLICY: (.other, .networkPolicy)
        case PROX_FDTYPE_CHANNEL: (.other, .channel)
        case PROX_FDTYPE_NEXUS: (.other, .nexus)
        case PROX_FDTYPE_ATALK: (.other, .appleTalk)
        default: (.other, .unknown(info.proc_fdtype))
        }
        self.init(info.proc_fd, kind, detail: detail)
    }
}

public struct ProcessFileReading: Sendable, Equatable {
    public static let most = 4_096
    public var files: [ProcessOpenFile]
    /// More than `files` when the program has more than `most`.
    public var total: Int
    /// #3302: there are more than `total`: the answer ended before the last one.
    public var isCut = false
    /// Seconds of a clock that nobody sets.
    public var time: Double
    public init(_ files: [ProcessOpenFile] = [], total: Int? = nil, time: Double = 0) {
        (self.files, self.total, self.time) = (files, total ?? files.count, time)
    }

    /// `wanted`: the kinds of the header (PROX_FDTYPE_) to read; a page of sockets asks for those alone.
    /// nil: macOS refuses, or the program is gone; `ask` finds out which.
    static func read(_ pid: Int32, only wanted: Set<Int32>? = nil, most: Int = ProcessFileReading.most, _ calls: ProcessFileCalls = .live) -> ProcessFileReading? {
        guard var all = calls.list(pid) else { return nil }
        if let wanted { all.removeAll { !wanted.contains(Int32(truncatingIfNeeded: $0.proc_fdtype)) } }
        let files = all.prefix(most).compactMap { calls.look(pid, $0) }
        // One that was closed since the list was made is left out. All of them: the program ended, or something is wrong. Of
        // one kind there can be a single one, and `ask` finds out by itself that a program has ended.
        guard !files.isEmpty || all.isEmpty || wanted != nil else { return nil }
        return ProcessFileReading(files, total: all.count > most ? all.count : files.count, time: calls.now())
    }
}

/// What reaches the kernel. A test gives its own.
struct ProcessFileCalls: Sendable {
    enum Answer<Info> {
        case given(Info), closed
        /// It is open, and macOS tells no more of it.
        case refused
    }
    var now: @Sendable () -> Double = NetworkReader.monotonicSeconds
    /// nil: refused.
    var list: @Sendable (_ pid: Int32) -> [proc_fdinfo]?
    var file: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<vnode_fdinfowithpath> = { _, _ in .refused }
    var socket: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<socket_fdinfo> = { _, _ in .refused }
    var pipe: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<pipe_fdinfo> = { _, _ in .refused }
    var memory: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<pshm_fdinfo> = { _, _ in .refused }
    var semaphore: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<psem_fdinfo> = { _, _ in .refused }
    var queue: @Sendable (_ pid: Int32, _ number: Int32) -> Answer<kqueue_fdinfo> = { _, _ in .refused }

    /// nil: it was closed meanwhile.
    fileprivate func look(_ pid: Int32, _ one: proc_fdinfo) -> ProcessOpenFile? {
        let number = one.proc_fd
        func made<Info>(_ answer: Answer<Info>, _ make: (Int32, Info) -> ProcessOpenFile) -> ProcessOpenFile? {
            switch answer {
            case .given(let info): make(number, info)
            case .closed: nil
            case .refused: ProcessOpenFile(one)
            }
        }
        return switch Int32(truncatingIfNeeded: one.proc_fdtype) {
        case PROX_FDTYPE_VNODE: made(file(pid, number), ProcessOpenFile.init)
        case PROX_FDTYPE_SOCKET: made(socket(pid, number), ProcessOpenFile.init)
        case PROX_FDTYPE_PIPE: made(pipe(pid, number), ProcessOpenFile.init)
        case PROX_FDTYPE_PSHM: made(memory(pid, number), ProcessOpenFile.init)
        case PROX_FDTYPE_PSEM: made(semaphore(pid, number), ProcessOpenFile.init)
        case PROX_FDTYPE_KQUEUE: made(queue(pid, number), ProcessOpenFile.init)
        default: ProcessOpenFile(one)
        }
    }

    private static func ask<Info>(_ pid: Int32, _ number: Int32, _ flavor: Int32, _ empty: Info) -> Answer<Info> {
        var info = empty
        let size = Int32(MemoryLayout<Info>.size)
        errno = 0
        let filled = withUnsafeMutableBytes(of: &info) { proc_pidfdinfo(pid, number, flavor, $0.baseAddress, size) }
        if filled == size { return .given(info) }
        // Measured: EBADF for a closed one, ESRCH without the program.
        return errno == EBADF || errno == ESRCH ? .closed : .refused
    }

    static let live = ProcessFileCalls(
        list: { pid in ProcessSource.withFiles(pid) { Array($0) } },
        file: { ask($0, $1, PROC_PIDFDVNODEPATHINFO, vnode_fdinfowithpath()) },
        socket: { ask($0, $1, PROC_PIDFDSOCKETINFO, socket_fdinfo()) },
        pipe: { ask($0, $1, PROC_PIDFDPIPEINFO, pipe_fdinfo()) },
        memory: { ask($0, $1, PROC_PIDFDPSHMINFO, pshm_fdinfo()) },
        semaphore: { ask($0, $1, PROC_PIDFDPSEMINFO, psem_fdinfo()) },
        queue: { ask($0, $1, PROC_PIDFDKQUEUEINFO, kqueue_fdinfo()) })
}
