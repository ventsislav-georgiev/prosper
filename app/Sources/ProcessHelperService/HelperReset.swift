import Darwin
import Foundation
import ProcessHelperCore

/// #3678: closes one TCP connection of another program. macOS has no call for it, so this Mac's own end gets a reset that looks as if
/// the other end had sent it: 40 bytes, over the loopback interface. The other end is told nothing.
enum HelperReset {
    /// A test gives its own.
    struct Outside {
        var find: (_ id: UInt64) -> HelperConnection.Look = HelperReset.find
        var program: (_ pid: Int32) -> ProcessRef.Look = ProcessRef.live
        /// An interface of this Mac has the address.
        var isOurs: (_ address: UInt32) -> Bool = HelperReset.isOurs
        /// 0, or the errno.
        var send: (_ packet: [UInt8], _ to: UInt32) -> Int32 = HelperReset.send
        var pause: () -> Void = { usleep(20_000) }
    }
    /// After each packet the list is read up to `looks` times.
    static let tries = 2, looks = 10

    /// - Returns: `done` only when the connection is not in the kernel's list any more. `timeout`: it was sent, and the list could not be read.
    static func close(_ asked: HelperConnection, _ ref: ProcessRef, _ outside: Outside = Outside()) -> (result: HelperResult, errno: Int32) {
        var wasSent = false, unread: Int32?
        for _ in 0..<tries {
            let isSame = outside.program(ref.pid) == .found(ref) && outside.isOurs(asked.local.address)
            // The last thing before the packet.
            switch outside.find(asked.id) {
            case .none: return (wasSent ? .done : .gone, 0)
            case .unreadable(let why): return (wasSent ? .timeout : .unreadable, why)
            case .found(let now) where isSame && now.isStill(asked):
                let why = outside.send(packet(from: now.remote, to: now.local, sequence: now.next), now.local.address)
                guard why == 0 else { return (wasSent ? .stillThere : why == EPERM ? .protectedByMacOS : .unreadable, why) }
                wasSent = true
            case .found, .otherKind: return (wasSent ? .stillThere : .gone, 0)
            }
            for _ in 0..<looks {
                outside.pause()
                let now = outside.find(asked.id)
                if now == .none { return (.done, 0) }
                if case .unreadable(let why) = now { unread = why } else { unread = nil }
            }
        }
        return unread.map { (.timeout, $0) } ?? (.stillThere, 0)
    }

    // MARK: the packet

    /// An IPv4 head and a TCP head with the sign "reset", both in the order of the network and with their sums. It may pass no router: the
    /// time to live is 1.
    static func packet(from: HelperConnection.End, to: HelperConnection.End, sequence: UInt32) -> [UInt8] {
        func bytes<Number: FixedWidthInteger>(_ number: Number) -> [UInt8] { withUnsafeBytes(of: number.bigEndian) { Array($0) } }
        let ends = bytes(from.address) + bytes(to.address)
        var ip: [UInt8] = [0x45, 0] + bytes(UInt16(40)) + [0, 0, 0, 0, 1, 6, 0, 0] + ends
        ip.replaceSubrange(10..<12, with: bytes(sum(ip)))
        var tcp = bytes(from.port) + bytes(to.port) + bytes(sequence) + bytes(UInt32(0)) + [0x50, 0x04, 0, 0, 0, 0, 0, 0]
        tcp.replaceSubrange(16..<18, with: bytes(sum(ends + [0, 6] + bytes(UInt16(tcp.count)) + tcp)))
        return ip + tcp
    }

    /// Of an even number of bytes, 40 at most: it cannot run over.
    private static func sum(_ bytes: [UInt8]) -> UInt16 {
        var all: UInt32 = 0
        for at in stride(from: 0, to: bytes.count - 1, by: 2) { all += UInt32(bytes[at]) << 8 | UInt32(bytes[at + 1]) }
        while all >> 16 != 0 { all = all & 0xffff + all >> 16 }
        return ~UInt16(truncatingIfNeeded: all)
    }

    /// Nobody but root gets this socket. Bound to lo0 before anything is sent, and closed after the one packet.
    private static func send(_ packet: [UInt8], _ to: UInt32) -> Int32 {
        guard packet.count == 40 else { return EINVAL }
        errno = 0
        func failure() -> Int32 { errno == 0 ? EIO : errno }
        var way = if_nametoindex("lo0"), on: Int32 = 1
        guard way != 0 else { return failure() }
        let raw = socket(AF_INET, SOCK_RAW, IPPROTO_RAW)
        guard raw >= 0 else { return failure() }
        defer { Darwin.close(raw) }
        guard setsockopt(raw, IPPROTO_IP, IP_BOUND_IF, &way, socklen_t(MemoryLayout.size(ofValue: way))) == 0,
              setsockopt(raw, IPPROTO_IP, IP_HDRINCL, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0 else { return failure() }
        // ip(4): here the length stands in this Mac's own order; the kernel turns it and makes the sum of the head anew.
        var packet = packet
        packet.replaceSubrange(2..<4, with: withUnsafeBytes(of: UInt16(40)) { Array($0) })
        var end = sockaddr_in()
        (end.sin_len, end.sin_family, end.sin_addr.s_addr) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET), to.bigEndian)
        let sent = withUnsafePointer(to: &end) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(raw, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return sent == packet.count ? 0 : failure()
    }

    static func isOurs(_ address: UInt32) -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard address != 0, getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).contains { one in
            guard let one, one.pointee.ifa_flags & UInt32(IFF_UP) != 0, let its = one.pointee.ifa_addr, its.pointee.sa_family == sa_family_t(AF_INET) else { return false }
            return its.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) } == address
        }
    }

    // MARK: the kernel's list

    static func find(_ id: UInt64) -> HelperConnection.Look {
        var frame = HelperFrame.Writer(.everyConnection)
        let why = ProcessHelperReads.connections(&frame)
        guard why == 0 else { return .unreadable(why) }
        guard let answer = HelperFrame.read(frame.data, .everyConnection), !answer.isCut else { return .unreadable(EOVERFLOW) }
        return look(id, in: answer.entries)
    }

    /// The records of one connection in net.inet.tcp.pcblist_n, by kind, and how long each is on the macOS this was made for. The list is
    /// not in the SDK; xnu has it in bsd/netinet/in_pcblist.c and the records in in_pcb.h, socketvar.h and tcp_var.h, packed to 4 bytes.
    private static let lengths: [Int: Int] = [1: 104, 2: 32, 4: 32, 8: 136, 16: 104, 32: 204]

    /// Of every connection the id is looked at, so one of another length anywhere says that this is another list.
    static func look(_ id: UInt64, in entries: [Data]) -> HelperConnection.Look {
        var found: [UInt8]?
        for entry in entries {
            let bytes = [UInt8](entry.prefix(36))
            guard bytes.count == 36, number(bytes, 0, 4) == 104, number(bytes, 4, 4) == 16 else { return .unreadable(EIO) }
            guard number(bytes, 28, 8) == id else { continue }          // inp_gencnt
            guard found == nil else { return .unreadable(EIO) }
            found = [UInt8](entry)
        }
        return found.map { connection(id, $0) } ?? .none
    }

    private static func connection(_ id: UInt64, _ entry: [UInt8]) -> HelperConnection.Look {
        var parts: [Int: [UInt8]] = [:], at = 0
        while at < entry.count {
            guard entry.count - at >= 8 else { return .unreadable(EIO) }
            let length = Int(number(entry, at, 4)), kind = Int(number(entry, at + 4, 4))
            guard lengths[kind] == length, length <= entry.count - at, parts[kind] == nil else { return .unreadable(EIO) }
            parts[kind] = Array(entry[at..<at + length])
            at += (length + 7) / 8 * 8
        }
        guard parts.count == lengths.count, let ends = parts[16], let owner = parts[1], let tcp = parts[32],
              number(owner, 36, 4) == UInt64(IPPROTO_TCP),                          // xso_protocol
              let pid = Int32(exactly: number(owner, 68, 4)), pid > 0,              // so_last_pid
              let delegate = Int32(exactly: number(owner, 72, 4)),                  // so_e_pid, 0 without one
              (0...10).contains(number(tcp, 36, 4)) else { return .unreadable(EIO) }
        guard number(ends, 44, 1) & 3 == 1 else { return .otherKind }               // inp_vflag: INP_IPV4 alone
        // inp_faddr and inp_laddr have 16 bytes each, and an IPv4 address is their last four; inp_fport and inp_lport.
        func end(_ address: Int, _ port: Int) -> HelperConnection.End {
            HelperConnection.End(address: UInt32(truncatingIfNeeded: number(ends, address, 4)).byteSwapped, port: UInt16(truncatingIfNeeded: number(ends, port, 2)).byteSwapped)
        }
        // t_state, and last_ack_sent: the kernel takes a reset with that very number only (tcp_input.c), not with rcv_nxt at 80, which is
        // ahead of it while an answer is held back.
        return .found(HelperConnection(id: id, owner: pid, delegate: delegate, local: end(76, 18), remote: end(60, 16),
                                       isEstablished: number(tcp, 36, 4) == UInt64(TSI_S_ESTABLISHED), next: UInt32(truncatingIfNeeded: number(tcp, 180, 4))))
    }

    /// Little end first. The caller has looked at the length.
    private static func number(_ bytes: [UInt8], _ at: Int, _ size: Int) -> UInt64 {
        bytes[at..<at + size].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}
